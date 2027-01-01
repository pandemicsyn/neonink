import AppKit
import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI

// MARK: - Imperative Formatting Request

/// Monotonic command token passed from toolbar actions into `EditorTextViewBridge`
/// so button taps execute the exact same real-undo-group path as keyboard shortcuts.
public struct EditorCommandRequest: Equatable, Sendable {
    public let id: Int
    public let command: EditorMarkdownCommand

    public init(id: Int, command: EditorMarkdownCommand) {
        self.id = id
        self.command = command
    }
}

// MARK: - TextKit 2 Markdown Source NSTextView

/// Native macOS 27 TextKit 2 plain-text Markdown source `NSTextView`.
/// Always instantiate with `MarkdownSourceTextView(usingTextLayoutManager: true)` or
/// `MarkdownSourceTextView.makeTextKit2Editor()` and never access `.layoutManager`
/// (which would force AppKit to fall back to TextKit 1).
@MainActor
public final class MarkdownSourceTextView: NSTextView {
    var foldColors: ThemePaletteColors? { cachedPreview?.theme.colors }
    var foldFontSize: CGFloat? { cachedPreview.map { CGFloat($0.theme.typography.fontSize) } }
    var folding: LiveFolding?
    var foldFilter: LiveFoldFilter?

    var videoViews: [Int: ReaderVideoView] = [:]
    private var videoUpdatePending = false

    @objc private func scheduleVideoUpdate() {
        guard !videoUpdatePending, livePreview?.hasVideos == true || !videoViews.isEmpty else { return }
        videoUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            self?.videoUpdatePending = false
            self?.updateVideos()
        }
    }

    var pendingPositionRestore: (() -> Void)?

    override public func layout() {
        super.layout()
        scheduleVideoUpdate()
        folding?.schedule()
        // SwiftUI can mount a zero-width editor for an entire run loop.
        // Wait for the real column width, then scroll outside the layout pass.
        if pendingPositionRestore != nil, !visibleRect.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self, let restore = pendingPositionRestore, !visibleRect.isEmpty else { return }
                pendingPositionRestore = nil
                restore()
            }
        }
    }

    private(set) var reopenedBody: NSRange?

    func invalidateReopenedBodyAfterEdit(_ range: Range<Int>) {
        let span = NSRange(range)
        if let queued = reopenedBody {
            reopenedBody = NSUnionRange(queued, span)
            return
        }
        reopenedBody = span
        // Composition and detached Undo can bypass didChangeText. Let the
        // storage transaction finish before asking for layout in that case.
        DispatchQueue.main.async { [weak self] in self?.refreshReopenedBody() }
    }

    private func refreshReopenedBody() {
        guard let span = reopenedBody else { return }
        reopenedBody = nil
        guard let content = textContentStorage, let length = textStorage?.length else { return }
        let lower = min(max(0, span.location), length)
        let upper = min(max(lower, NSMaxRange(span)), length)
        guard lower < upper,
              let start = content.location(content.documentRange.location, offsetBy: lower),
              let end = content.location(content.documentRange.location, offsetBy: upper),
              let range = NSTextRange(location: start, end: end) else { return }
        textLayoutManager?.invalidateLayout(for: range)
        // Paragraphs cached while hidden have no Live styling, and the line
        // below still has the fold’s spacing.
        if let storage = textStorage {
            let paragraphs = storage.mutableString.paragraphRange(for: NSRange(location: lower, length: upper - lower))
            content.performEditingTransaction { storage.edited(.editedAttributes, range: paragraphs, changeInLength: 0) }
        }
        needsDisplay = true
    }

    weak var writingHistory: UsageHistory?

    override public func insertText(_ input: Any, replacementRange: NSRange) {
        guard let history = writingHistory, history.enabled, let storage = textStorage else {
            super.insertText(input, replacementRange: replacementRange)
            return
        }
        let range = replacementRange.location == NSNotFound ? (hasMarkedText() ? markedRange() : selectedRange()) : replacementRange
        let before = storage.length
        super.insertText(input, replacementRange: replacementRange)
        guard range.location <= before, range.length <= before - range.location,
              storage.length - (before - range.length) <= 1024,
              let text = input as? String ?? (input as? NSAttributedString)?.string,
              !text.isEmpty, storage.length == before - range.length + text.utf16.count else { return }
        let buffer = storage.mutableString
        // The common case checks two UTF-16 units, regardless of document size.
        if let byte = text.utf8.first, byte < 128, text.utf8.count == 1 {
            guard byte >= 48, CharacterSet.alphanumerics.contains(UnicodeScalar(byte)),
                  buffer.character(at: range.location) == UInt16(byte) else { return }
            if range.location > 0, let previous = UnicodeScalar(buffer.character(at: range.location - 1)) {
                if CharacterSet.alphanumerics.contains(previous) { return }
                if range.location >= 2, previous == "'" || previous == "’" || previous == "." {
                    let context = buffer.substring(with: NSRange(location: range.location - 2, length: 2))
                    history.typed((context + text).usageWords - context.usageWords)
                    return
                }
            }
            history.typed(1)
            return
        }
        guard buffer.substring(with: NSRange(location: range.location, length: text.utf16.count)) == text else { return }
        let prefix = range.location == 0 ? "" : buffer.substring(with: buffer.rangeOfComposedCharacterSequence(at: range.location - 1))
        history.typed((prefix + text).usageWords - prefix.usageWords)
    }

    override public func didChangeText() {
        refreshReopenedBody()
        super.didChangeText()
    }

    private var movingDown = false

    override public func moveDown(_ sender: Any?) {
        movingDown = true
        defer { movingDown = false }
        super.moveDown(sender)
    }

    override public func moveRight(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, let span = foldFilter?.hidden.first(where: { $0.lowerBound == selection.location + 1 }) {
            if span.upperBound < textStorage?.length ?? 0 {
                let next = NSRange(location: span.upperBound, length: 0)
                setSelectedRange(next)
                scrollRangeToVisible(next)
            }
            return
        }
        super.moveRight(sender)
    }

    override public func moveLeft(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, let span = foldFilter?.hidden.first(where: { $0.upperBound == selection.location }) {
            let previous = NSRange(location: max(0, span.lowerBound - 1), length: 0)
            setSelectedRange(previous)
            scrollRangeToVisible(previous)
            return
        }
        super.moveLeft(sender)
    }

    /// Inspect every range before AppKit can start a sequence of edits.
    /// Revealing one selection must not short-circuit the others.
    func revealSelectedFolds(backward: Bool? = nil) -> Bool {
        guard let foldFilter else { return false }
        var revealed = false
        for value in selectedRanges {
            var range = value.rangeValue
            if range.length == 0 {
                guard let backward else { continue }
                if backward {
                    guard range.location > 0 else { continue }
                    range = NSRange(location: range.location - 1, length: 1)
                }
            }
            if foldFilter.reveal(range, editing: backward != nil) { revealed = true }
        }
        return revealed
    }

    override public func deleteBackward(_ sender: Any?) {
        if !revealSelectedFolds(backward: true) { super.deleteBackward(sender) }
    }

    override public func deleteForward(_ sender: Any?) {
        if !revealSelectedFolds(backward: false) { super.deleteForward(sender) }
    }

    override public func deleteWordBackward(_ sender: Any?) {
        if !revealSelectedFolds(backward: true) { super.deleteWordBackward(sender) }
    }

    override public func deleteWordForward(_ sender: Any?) {
        if !revealSelectedFolds(backward: false) { super.deleteWordForward(sender) }
    }

    override public func deleteToBeginningOfLine(_ sender: Any?) {
        if !revealSelectedFolds(backward: true) { super.deleteToBeginningOfLine(sender) }
    }

    override public func deleteToEndOfLine(_ sender: Any?) {
        if !revealSelectedFolds(backward: false) { super.deleteToEndOfLine(sender) }
    }

    override public func deleteToBeginningOfParagraph(_ sender: Any?) {
        if !revealSelectedFolds(backward: true) { super.deleteToBeginningOfParagraph(sender) }
    }

    override public func deleteToEndOfParagraph(_ sender: Any?) {
        if !revealSelectedFolds(backward: false) { super.deleteToEndOfParagraph(sender) }
    }

    override public func cut(_ sender: Any?) {
        if !revealSelectedFolds() { super.cut(sender) }
    }

    override public func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard !revealSelectedFolds() else { return false }
        return super.readSelection(from: board, type: type)
    }

    override public func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .string, let projection, let text = textStorage?.mutableString {
            let ranges = selectedRanges.map(\.rangeValue)
            if ranges.contains(where: { range in projection.hidden.contains { NSIntersectionRange(NSRange($0), range).length > 0 } }) {
                return board.setString(ranges.map { text.substring(with: $0) }.joined(separator: "\n"), forType: type)
            }
        }
        return super.writeSelection(to: board, type: type)
    }

    override public func accessibilityChildren() -> [Any]? {
        guard let folding, !folding.buttons.isEmpty else { return super.accessibilityChildren() }
        let inherited = (super.accessibilityChildren() ?? []).filter { !($0 is FoldButton) }
        let arrival = folding.arrivalButton.map { [$0 as NSButton] } ?? []
        return inherited.filter { !($0 is ShowSectionButton) }
            + (folding.buttons.values.map { $0 as NSButton } + arrival).sorted { $0.frame.minY < $1.frame.minY }
    }

    override public func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        if let foldFilter {
            for value in ranges {
                let range = value.rangeValue
                if range.length == 0, range.location > 0, range.location == textStorage?.length,
                   foldFilter.hidden.last?.upperBound == range.location {
                    // AppKit sends Down on the last visible line to EOF,
                    // which is inside the final skipped paragraph.
                    if movingDown, let last = foldFilter.hidden.last {
                        let edge = NSRange(location: max(0, last.lowerBound - 1), length: 0)
                        super.setSelectedRanges([NSValue(range: edge)], affinity: affinity, stillSelecting: stillSelecting)
                        return
                    }
                    foldFilter.reveal(NSRange(location: range.location - 1, length: 1))
                } else {
                    foldFilter.reveal(NSRange(location: range.location, length: 0))
                }
                // The exclusive end of a visible heading can be the first hidden offset.
                if range.length > 0, foldFilter.map.contains(NSMaxRange(range) - 1) {
                    foldFilter.reveal(NSRange(location: NSMaxRange(range), length: 0))
                }
            }
        }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
    }

    override public func scrollRangeToVisible(_ range: NSRange) {
        foldFilter?.reveal(range)
        // Unfolding can leave TextKit without any layout. AppKit would then
        // shrink the view while scrolling and leave the target out of reach.
        if let layout = textLayoutManager, layout.usageBoundsForTextContainer.height == 0 {
            layout.textViewportLayoutController.layoutViewport()
        }
        // Reopened text has only an estimated height until it is laid out.
        // Scrolling lays it out, which can move the target out of view.
        var top = lineTop(at: range.location)
        for _ in 0..<3 {
            super.scrollRangeToVisible(range)
            let settled = lineTop(at: range.location)
            guard let previous = top, let settled, abs(settled - previous) > 1 else { break }
            top = settled
        }
    }

    /// The receipt makes the viewport shorter once. Keep a link that was just
    /// added in view after that resize, unless the writer has moved on.
    var insertionAwaitingResize: NSRange?

    func keepInsertionVisibleAfterResize() {
        guard let insertion = insertionAwaitingResize else { return }
        insertionAwaitingResize = nil
        guard insertion == selectedRange(), let window else { return }
        let caret = convert(window.convertFromScreen(firstRect(forCharacterRange: insertion, actualRange: nil)), from: nil)
        if caret.maxY > visibleRect.maxY { scrollRangeToVisible(insertion) }
    }

    private func lineTop(at offset: Int) -> CGFloat? {
        // The end of the note has no fragment of its own. Use the last line.
        guard let layout = textLayoutManager, let content = textContentStorage, let length = textStorage?.length, length > 0,
              let location = content.location(content.documentRange.location, offsetBy: min(offset, length - 1)) else { return nil }
        return layout.textLayoutFragment(for: location)?.layoutFragmentFrame.minY
    }

    private func blocksUserEdit(_ range: NSRange) -> Bool {
        guard foldFilter?.reveal(range, editing: true) == true, range.length > 0 else { return false }
        return undoManager?.isUndoing != true && undoManager?.isRedoing != true
    }

    override public func shouldChangeText(inRanges ranges: [NSValue], replacementStrings strings: [String]?) -> Bool {
        if foldFilter != nil {
            var blocked = false
            // A drag can name the insertion point before its deletion. Check
            // destructive ranges before an insertion can reveal that fold.
            for value in ranges where value.rangeValue.length > 0 && blocksUserEdit(value.rangeValue) { blocked = true }
            for value in ranges where value.rangeValue.length == 0 { _ = blocksUserEdit(value.rangeValue) }
            if blocked { return false }
        }
        return super.shouldChangeText(inRanges: ranges, replacementStrings: strings)
    }

    override public func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        if blocksUserEdit(affectedCharRange) { return false }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    private var projection: LiveFoldMap? {
        guard let map = foldFilter?.map, !map.hidden.isEmpty else { return nil }
        return map
    }

    override public func accessibilityValue() -> String? {
        guard let map = projection, let storage = textStorage else { return super.accessibilityValue() }
        return map.text(storage, NSRange(location: 0, length: map.visible(storage.length)))?.string
    }

    override public func setAccessibilityValue(_ value: Any?) {
        if projection == nil { super.setAccessibilityValue(value) }
    }

    override public func setAccessibilitySelectedText(_ text: String?) {
        if projection == nil { super.setAccessibilitySelectedText(text) }
    }

    override public func accessibilityNumberOfCharacters() -> Int {
        guard let map = projection else { return super.accessibilityNumberOfCharacters() }
        return map.visible(textStorage?.length ?? 0)
    }

    override public func accessibilityString(for range: NSRange) -> String? {
        guard let map = projection, let storage = textStorage else { return super.accessibilityString(for: range) }
        return map.text(storage, range)?.string
    }

    override public func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard let map = projection, let storage = textStorage else { return super.accessibilityAttributedString(for: range) }
        return map.text(storage, range)
    }

    override public func accessibilityRTF(for range: NSRange) -> Data? {
        guard projection != nil else { return super.accessibilityRTF(for: range) }
        guard let text = accessibilityAttributedString(for: range) else { return nil }
        return text.rtf(from: NSRange(location: 0, length: text.length), documentAttributes: [:])
    }

    override public func accessibilityInsertionPointLineNumber() -> Int {
        guard projection != nil else { return super.accessibilityInsertionPointLineNumber() }
        return accessibilityLine(for: accessibilitySelectedTextRange().location)
    }

    override public func accessibilityLine(for index: Int) -> Int {
        guard projection != nil else { return super.accessibilityLine(for: index) }
        guard let s = accessibilityValue() as NSString?, index >= 0, index <= s.length else { return NSNotFound }
        var line = 0, start = 0
        while start < index {
            start = NSMaxRange(s.lineRange(for: NSRange(location: start, length: 0)))
            if start <= index, start < s.length || (CharacterSet.newlines as NSCharacterSet).characterIsMember(s.character(at: start - 1)) { line += 1 }
        }
        return line
    }

    override public func accessibilityRange(forLine line: Int) -> NSRange {
        guard projection != nil else { return super.accessibilityRange(forLine: line) }
        let missing = NSRange(location: NSNotFound, length: 0)
        guard let s = accessibilityValue() as NSString?, line >= 0 else { return missing }
        var p = 0
        for _ in 0..<line {
            guard p < s.length else { return missing }
            p = NSMaxRange(s.lineRange(for: NSRange(location: p, length: 0)))
            if p == s.length && !(CharacterSet.newlines as NSCharacterSet).characterIsMember(s.character(at: p - 1)) { return missing }
        }
        return s.lineRange(for: NSRange(location: p, length: 0))
    }

    override public func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let map = projection else { return super.accessibilityFrame(for: range) }
        guard let r = map.full(range, length: textStorage?.length ?? 0) else { return .zero }
        return super.accessibilityFrame(for: r)
    }

    override public func accessibilityRange(for point: NSPoint) -> NSRange {
        let r = super.accessibilityRange(for: point)
        return projection?.visible(r) ?? r
    }

    override public func accessibilityRange(for index: Int) -> NSRange {
        guard projection != nil else { return super.accessibilityRange(for: index) }
        guard let s = accessibilityValue() as NSString?, index >= 0, index < s.length else { return NSRange(location: NSNotFound, length: 0) }
        return s.rangeOfComposedCharacterSequence(at: index)
    }

    override public func accessibilityStyleRange(for index: Int) -> NSRange {
        guard let map = projection else { return super.accessibilityStyleRange(for: index) }
        var range = NSRange(location: NSNotFound, length: 0)
        guard let storage = textStorage, index >= 0, index < map.visible(storage.length) else { return range }
        _ = storage.attributes(at: map.full(index), effectiveRange: &range)
        return map.visible(range)
    }

    override public func accessibilitySelectedText() -> String? {
        guard projection != nil else { return super.accessibilitySelectedText() }
        return accessibilityString(for: accessibilitySelectedTextRange())
    }

    override public func accessibilitySelectedTextRange() -> NSRange {
        guard let map = projection else { return super.accessibilitySelectedTextRange() }
        return map.visible(selectedRange())
    }

    override public func accessibilitySelectedTextRanges() -> [NSValue]? {
        guard let map = projection else { return super.accessibilitySelectedTextRanges() }
        return selectedRanges.map { NSValue(range: map.visible($0.rangeValue)) }
    }

    override public func setAccessibilitySelectedTextRange(_ range: NSRange) {
        guard let map = projection else { return super.setAccessibilitySelectedTextRange(range) }
        if let full = map.full(range, length: textStorage?.length ?? 0) { setSelectedRange(full) }
    }

    override public func setAccessibilitySelectedTextRanges(_ ranges: [NSValue]?) {
        guard let map = projection else { return super.setAccessibilitySelectedTextRanges(ranges) }
        guard let ranges, !ranges.isEmpty else { return }
        let full = ranges.compactMap { map.full($0.rangeValue, length: textStorage?.length ?? 0) }
        if full.count == ranges.count { selectedRanges = full.map { NSValue(range: $0) } }
    }

    override public func accessibilityVisibleCharacterRange() -> NSRange {
        guard let map = projection, let layout = textLayoutManager, let content = textContentStorage else {
            return super.accessibilityVisibleCharacterRange()
        }
        let rect = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let start = layout.textLayoutFragment(for: NSPoint(x: 0, y: max(0, rect.minY)))?.rangeInElement.location
        var visible = NSRange(location: NSNotFound, length: 0)
        layout.enumerateTextLayoutFragments(from: start, options: []) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.minY >= rect.maxY { return false }
            if frame.maxY > rect.minY {
                let range = fragment.rangeInElement
                let lower = content.offset(from: content.documentRange.location, to: range.location)
                let upper = content.offset(from: content.documentRange.location, to: range.endLocation)
                let span = NSRange(lower..<upper)
                visible = visible.location == NSNotFound ? span : NSUnionRange(visible, span)
            }
            return true
        }
        return visible.location == NSNotFound ? NSRange(location: 0, length: 0) : map.visible(visible)
    }

    /// Dedicated fallback undo manager when not attached to a window or delegate.
    public var fallbackUndoManager: UndoManager?

    var onResearchSelection: (() -> Void)?

    override public func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        if selectedRange().length > 0, onResearchSelection != nil, let menu {
            let item = NSMenuItem(title: "Research Selection…", action: #selector(researchSelectedText), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: PassageResearch.symbol, accessibilityDescription: nil)
            menu.addItem(.separator())
            menu.addItem(item)
        }
        return menu
    }

    @objc private func researchSelectedText() { onResearchSelection?() }

    var completion: EditorCompletionController?
    weak var dictationPreview: EditorSuggestionController?
    var suggestion: EditorSuggestionController?
    weak var modelHint: EditorModelHint?

    override public func doCommand(by selector: Selector) {
        if completion?.handle(selector) == true || suggestion?.handle(selector) == true { return }
        super.doCommand(by: selector)
    }

    var onCancelDraft: (() -> Void)?

    override public func cancelOperation(_ sender: Any?) {
        let cancel = #selector(cancelOperation(_:))
        if completion?.handle(cancel) == true || suggestion?.handle(cancel) == true { return }
        if let onCancelDraft, !hasMarkedText(), enclosingScrollView?.isFindBarVisible != true {
            onCancelDraft()
        } else {
            // No AppKit superclass implements this action, so calling `super` raises an exception.
            // Pass the command on as AppKit does for a view without this override.
            nextResponder?.doCommand(by: cancel)
        }
    }

    /// SwiftUI can update the representable before AppKit attaches its scroll view.
    /// Wait for both events and finish the handoff outside the current layout pass.
    var pendingFocus: ((MarkdownSourceTextView) -> Void)? {
        didSet { scheduleFocusIfAttached() }
    }

    /// Composition can change the text without the usual editing callbacks.
    override public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        closeSuggestions()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    func closeSuggestions() {
        completion?.close()
        suggestion?.close()
        dictationPreview?.close()
    }

    private weak var videoClip: NSClipView?

    override public func viewDidMoveToWindow() {
        closeSuggestions()
        super.viewDidMoveToWindow()
        if let videoClip { NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: videoClip) }
        videoClip = window == nil ? nil : enclosingScrollView?.contentView
        if let videoClip {
            videoClip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scheduleVideoUpdate), name: NSView.boundsDidChangeNotification, object: videoClip)
        }
        scheduleVideoUpdate()
        // AppKit can leave a mounted text view unregistered until its editable state changes.
        if window != nil { updateDragTypeRegistration() }
        scheduleFocusIfAttached()
    }

    private func scheduleFocusIfAttached() {
        guard pendingFocus != nil, window != nil, isEditable else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, window != nil, isEditable, let focus = pendingFocus else { return }
            pendingFocus = nil
            focus(self)
        }
    }

    /// Invoked on `Cmd+S` when this text view is first responder and not in IME composition.
    public var onSaveShortcut: (() -> Void)?

    /// Invoked on `Cmd+Return` when this text view is first responder and not in IME composition.
    public var onReturnToReaderShortcut: (() -> Void)?

    private(set) var livePreview: MarkdownLivePreview?
    private var cachedPreview: (document: LivePreviewDocument, theme: ResolvedThemeSnapshot, preview: MarkdownLivePreview)?
    var onOpenLink: ((String) -> Void)?
    var pendingHistoryRestore: (() -> Void)?
    private(set) var linkPoint = NSPoint.zero

    static let conflictAccessibilityHelp = "Edit your changes. Review them against the saved file before saving."
    static let draftAccessibilityHelp = "Edit Markdown in Live Preview. This note stays in Neon Ink until you save it. Command-S saves the note."

    public nonisolated static let sourceAccessibilityHelp =
        "Edit Markdown source. Changes save automatically. Command-S saves now. Command-Return returns to the rendered paragraph."

    public nonisolated static let livePreviewAccessibilityHelp =
        "Edit Markdown in Live Preview. Move the insertion point to see formatting. Command-click a link to open it. Option-Command-Return toggles a task, shows image options or previews a 3D model. Changes save automatically. Command-S saves now."

    func setPresentation(_ document: LivePreviewDocument?, theme: ResolvedThemeSnapshot) {
        closeSuggestions()
        let position = MarkdownViewport.capture(in: self)
        if document == nil || cachedPreview?.document.fileURL != document?.fileURL {
            folding?.detach()
            folding = nil
        }
        livePreview?.detach()
        if let document {
            if cachedPreview?.document != document || cachedPreview?.theme != theme {
                cachedPreview = (document, theme, MarkdownLivePreview(document: document, theme: theme))
            }
            livePreview = cachedPreview?.preview
        } else {
            livePreview = nil
        }
        applyThemeSnapshot(theme)
        livePreview?.attach(to: self)
        if let foldFilter, !foldFilter.hidden.isEmpty { textContentStorage?.delegate = foldFilter }
        modelHint?.refresh()
        setAccessibilityHelp(document == nil ? Self.sourceAccessibilityHelp : Self.livePreviewAccessibilityHelp)
        position?.restore(in: self)
    }

    var researchCovered = false {
        didSet {
            if oldValue, !researchCovered { folding?.resumeSync() }
            if researchCovered { for view in videoViews.values { view.player?.pause() } }
            if researchCovered, window?.firstResponder === self { window?.makeFirstResponder(nil) }
            if oldValue != researchCovered { modelHint?.refresh() }
        }
    }

    override public var acceptsFirstResponder: Bool { !researchCovered && super.acceptsFirstResponder }

    override public func becomeFirstResponder() -> Bool {
        guard !researchCovered else { return false }
        let accepted = super.becomeFirstResponder()
        // AppKit focuses the view before a click moves the caret. Wait for mouseDown so the
        // old caret’s line, usually the title, doesn’t show its Markdown during the press.
        if accepted, !isFocusingFromClick { livePreview?.selectionDidChange() }
        modelHint?.refresh()
        return accepted
    }

    private var isFocusingFromClick: Bool {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown,
              let window, event.window === window, let frame = window.contentView?.superview else { return false }
        return frame.hitTest(event.locationInWindow) === self
    }

    override public func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { closeSuggestions() }
        modelHint?.refresh()
        if accepted { livePreview?.selectionDidChange(focused: enclosingScrollView?.isFindBarVisible == true) }
        return accepted
    }

    private(set) var selectionAtMouseDown: NSRange?

    override public func mouseDown(with event: NSEvent) {
        // The caret may not have moved, so reveal its line even without a selection change.
        defer {
            livePreview?.selectionDidChange(focused: window?.firstResponder === self || enclosingScrollView?.isFindBarVisible == true)
        }
        linkPoint = convert(event.locationInWindow, from: nil)
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if event.clickCount == 1, flags.isEmpty || (flags == .command && onOpenLink != nil),
           livePreview?.handleClick(at: convert(event.locationInWindow, from: nil),
                                    openLink: flags == .command ? onOpenLink : nil, download: onOpenLink) == true { return }
        selectionAtMouseDown = selectedRange()
        defer { selectionAtMouseDown = nil }
        super.mouseDown(with: event)
    }

    /// Active plain-text attributes matching the current `ResolvedThemeSnapshot`.
    public private(set) var editorTypingAttributes: [NSAttributedString.Key: Any] = [:]

    /// True while normalizing a non-LF paste or delegate insertion to avoid re-entrancy.
    var isNormalizingIncomingEdit = false

    override public var undoManager: UndoManager? {
        super.undoManager ?? fallbackUndoManager
    }

    /// Creates a TextKit 2 `MarkdownSourceTextView` configured for exact plain LF-normalized Markdown source.
    public static func makeTextKit2Editor(
        accessibilityLabel: String = "Markdown source editor"
    ) -> MarkdownSourceTextView {
        let textView = MarkdownSourceTextView(usingTextLayoutManager: true)
        textView.configureForPlainMarkdownSource(accessibilityLabel: accessibilityLabel)
        return textView
    }

    /// Applies plain-text, non-substituting, accessible editor defaults without touching `.layoutManager`.
    public func configureForPlainMarkdownSource(
        accessibilityLabel: String = "Markdown source editor"
    ) {
        isEditable = true
        isSelectable = true
        isRichText = false
        importsGraphics = false
        allowsImageEditing = false
        allowsUndo = true
        usesFontPanel = false
        usesRuler = false
        usesInspectorBar = false
        usesFindBar = true

        // Disable all smart substitutions and automatic text mutations.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        isAutomaticTextCompletionEnabled = false

        isHorizontallyResizable = false
        isVerticallyResizable = true
        autoresizingMask = [.width]
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        drawsBackground = true
        textContainerInset = NSSize(width: 40, height: 28)

        textContainer?.widthTracksTextView = true
        textContainer?.heightTracksTextView = false
        textContainer?.lineFragmentPadding = 0
        textContainer?.containerSize = NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude)

        setAccessibilityRole(.textArea)
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityHelp(Self.sourceAccessibilityHelp)
    }

    /// Applies theme colors and source typography without registering an undo action or losing selection.
    public func applyThemeSnapshot(_ snapshot: ResolvedThemeSnapshot, restyleStorage: Bool = true) {
        let colors = snapshot.colors
        backgroundColor = colors.readerBackground.nsColor
        insertionPointColor = colors.accent.nsColor
        selectedTextAttributes = [
            .backgroundColor: colors.selection.nsColor
        ]

        let attributes = livePreview == nil ? MarkdownDocumentRenderer.sourceAttributes(for: snapshot) : MarkdownLivePreview.bodyAttributes(for: snapshot)
        editorTypingAttributes = attributes
        typingAttributes = attributes

        guard restyleStorage, let storage = textStorage, storage.length > 0 else {
            return
        }

        let savedSelection = selectedRange()
        let fullRange = NSRange(location: 0, length: storage.length)
        if let contentStorage = textContentStorage {
            contentStorage.performEditingTransaction {
                storage.setAttributes(attributes, range: fullRange)
            }
        } else {
            storage.beginEditing()
            storage.setAttributes(attributes, range: fullRange)
            storage.endEditing()
        }

        if !hasMarkedText() {
            let safeSelection = EditorSelection.safeRange(savedSelection, in: string as NSString)
            if selectedRange() != safeSelection {
                setSelectedRange(safeSelection)
            }
        }
        typingAttributes = attributes
    }

    /// Replaces the document without registering an undo action. Clears existing history
    /// unless the caller passes clearUndoStack: false.
    public func replaceDocumentTextWithoutUndo(
        _ rawText: String,
        selection: EditorSelection,
        clearUndoStack: Bool = true,
        preservingViewport: Bool = false
    ) {
        completion?.reset()
        suggestion?.close()
        dictationPreview?.close()
        let normalized = EditorSourceNormalizer.normalizeToLF(rawText)
        var position = preservingViewport ? MarkdownViewport.capture(in: self) : nil
        if let offset = position?.offset {
            position?.offset = EditorSourceChange(from: string, to: normalized).offset(offset)
        }
        defer { position?.restore(in: self) }
        reopenedBody = nil
        folding?.resetForReplacement()
        defer { folding?.finishReplacement() }
        let attributed = NSAttributedString(string: normalized, attributes: editorTypingAttributes)

        if let storage = textStorage {
            if let contentStorage = textContentStorage {
                contentStorage.performEditingTransaction {
                    storage.setAttributedString(attributed)
                }
            } else {
                storage.beginEditing()
                storage.setAttributedString(attributed)
                storage.endEditing()
            }
        } else {
            string = normalized
        }

        if clearUndoStack {
            undoManager?.removeAllActions()
        }

        let safeSelection = selection.clamped(to: normalized).nsRange
        setSelectedRange(safeSelection)
        if !editorTypingAttributes.isEmpty {
            typingAttributes = editorTypingAttributes
        }
    }

    /// Applies an external same-document text change (such as merging a conflict hunk) as a single undoable edit.
    @discardableResult
    public func applyExternalTextChangeUndoably(
        to rawText: String,
        selection: EditorSelection,
        actionName: String = "Merge External Text"
    ) -> Bool {
        let normalized = EditorSourceNormalizer.normalizeToLF(rawText)
        let current = string
        guard !SourceTextCodec.utf8BytesEqual(normalized, current) else {
            let safeSel = selection.clamped(to: current).nsRange
            if !hasMarkedText(), selectedRange() != safeSel {
                setSelectedRange(safeSel)
            }
            return false
        }

        guard isEditable else {
            replaceDocumentTextWithoutUndo(normalized, selection: selection, clearUndoStack: false)
            return true
        }

        let (diffRange, replacement) = EditorSourceChange.minimalUTF16Replacement(from: current, to: normalized)
        // The session already accepted this replacement. Reveal before the
        // user-edit preflight so view and session cannot diverge.
        foldFilter?.reveal(diffRange, editing: true)
        let resultingRange = selection.clamped(to: normalized).nsRange
        let edit = EditorTextEdit(
            replacementRange: diffRange,
            replacementText: replacement,
            resultingSelection: resultingRange,
            actionName: actionName
        )
        return applyUndoableEdit(edit)
    }

    /// Executes a Markdown formatting command inside a real `UndoManager` undo group.
    @discardableResult
    public func applyMarkdownCommand(_ command: EditorMarkdownCommand) -> Bool {
        guard isEditable else { return false }
        if hasMarkedText() {
            unmarkText()
        }
        guard let edit = EditorMarkdownFormatter.makeEdit(
            command: command,
            in: string,
            selection: selectedRange()
        ) else {
            return false
        }
        return applyUndoableEdit(edit)
    }

    /// Inserts plain LF-normalized text over `range`, or the current selection, as a single undoable group.
    @discardableResult
    public func insertPlainLFText(
        _ rawText: String, replacing range: NSRange? = nil, actionName: String = "Paste"
    ) -> Bool {
        guard isEditable else { return false }
        if hasMarkedText() {
            unmarkText()
        }
        let normalized = EditorSourceNormalizer.normalizeToLF(rawText)
        let safeRange = EditorSelection.safeRange(range ?? selectedRange(), in: string as NSString)
        let endLocation = safeRange.location + (normalized as NSString).length
        let edit = EditorTextEdit(
            replacementRange: safeRange,
            replacementText: normalized,
            resultingSelection: NSRange(location: endLocation, length: 0),
            actionName: actionName
        )
        return applyUndoableEdit(edit)
    }

    /// Applies an `EditorTextEdit` through AppKit's native undoable text-change pipeline.
    @discardableResult
    public func applyUndoableEdit(_ edit: EditorTextEdit) -> Bool {
        guard isEditable else { return false }

        let safeRange = EditorSelection.safeRange(edit.replacementRange, in: string as NSString)
        if blocksUserEdit(safeRange) { return false }
        let normalizedReplacement = EditorSourceNormalizer.normalizeToLF(edit.replacementText)

        breakUndoCoalescing()

        let activeUndo: UndoManager? = {
            guard let undo = undoManager,
                  undo.isUndoRegistrationEnabled,
                  !undo.isUndoing,
                  !undo.isRedoing else {
                return nil
            }
            return undo
        }()

        // Always pair only our own undo group. Never manually close an implicit `groupsByEvent`
        // level-1 group or toggle `groupsByEvent`: `NSUndoManager` schedules a run-loop callback
        // (`_endUndoGroupRemovingIfEmpty:`) for each implicit event group, so closing it manually
        // leaves subsequent `_registerUndoObject:` calls without an open group and throws an
        // uncaught `NSInternalInconsistencyException` when the run loop drains.
        activeUndo?.beginUndoGrouping()
        defer {
            activeUndo?.endUndoGrouping()
        }

        let previousNormalizing = isNormalizingIncomingEdit
        isNormalizingIncomingEdit = true
        let allowed = shouldChangeText(in: safeRange, replacementString: normalizedReplacement)
        isNormalizingIncomingEdit = previousNormalizing

        guard allowed else {
            return false
        }

        if let storage = textStorage {
            storage.beginEditing()
            storage.replaceCharacters(in: safeRange, with: normalizedReplacement)
            let insertedLength = (normalizedReplacement as NSString).length
            if insertedLength > 0, !editorTypingAttributes.isEmpty {
                let insertedRange = NSRange(location: safeRange.location, length: insertedLength)
                storage.setAttributes(editorTypingAttributes, range: insertedRange)
            }
            storage.endEditing()
        }

        didChangeText()
        breakUndoCoalescing()
        activeUndo?.setActionName(edit.actionName)

        let safeFinalSelection = EditorSelection.safeRange(edit.resultingSelection, in: string as NSString)
        setSelectedRange(safeFinalSelection)
        if !editorTypingAttributes.isEmpty {
            typingAttributes = editorTypingAttributes
        }
        scrollRangeToVisible(safeFinalSelection)
        return true
    }

    // MARK: - Paste and Drop

    var attachments: EditorAttachmentController?

    override public func paste(_ sender: Any?) {
        paste(from: .general)
    }

    override public func pasteAsPlainText(_ sender: Any?) {
        paste(from: .general, plain: true)
    }

    override public var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + (attachments == nil ? [] : EditorAttachmentController.types)
    }

    override public var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + EditorAttachmentController.types
    }

    override public func dragOperation(for dragInfo: NSDraggingInfo, type: NSPasteboard.PasteboardType) -> NSDragOperation {
        let standard = super.dragOperation(for: dragInfo, type: type) // Native insertion indicator.
        guard EditorAttachmentController.accepts(dragInfo.draggingPasteboard) else { return standard }
        return isEditable && attachments != nil && dragInfo.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }

    override public func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let board = sender.draggingPasteboard
        guard EditorAttachmentController.accepts(board) else { return super.performDragOperation(sender) }
        defer { cleanUpAfterDragOperation() }
        guard isEditable, let attachments else { return false }
        let offset = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
        attachments.receive(board, in: self, at: offset)
        return true
    }

    // MARK: - Keyboard Shortcuts

    /// Place feedback beside the insertion point, since no click set it.
    private func openAtInsertionPoint(_ href: String, using open: (String) -> Void) {
        if let window {
            let caret = firstRect(forCharacterRange: selectedRange(), actualRange: nil)
            let rect = convert(window.convertFromScreen(caret), from: nil)
            linkPoint = NSPoint(x: rect.midX, y: rect.midY)
        } else {
            linkPoint = NSPoint(x: visibleRect.midX, y: visibleRect.midY)
        }
        open(href)
    }

    /// The usual link route checks access and never downloads without asking.
    func previewSelectedModel() -> Bool {
        guard let model = livePreview?.selectedModel, let onOpenLink else { return false }
        openAtInsertionPoint(model.href, using: onOpenLink)
        return true
    }

    override public func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let inherited = super.accessibilityCustomActions()
        if let image = livePreview?.selectedAttachment, onOpenLink != nil {
            return (inherited ?? []) + [NSAccessibilityCustomAction(name: "Show attachment options for \(image.imageDescription)") { [weak self] in
                guard let self, livePreview?.selectedAttachment?.href == image.href, let onOpenLink else { return false }
                openAtInsertionPoint(image.href, using: onOpenLink)
                return true
            }]
        }
        if let model = livePreview?.selectedModel, onOpenLink != nil {
            let preview = NSAccessibilityCustomAction(name: "Preview model \(model.name)") { [weak self] in
                guard let self, livePreview?.selectedModel?.href == model.href else { return false }
                return previewSelectedModel()
            }
            guard livePreview?.canToggleTaskAtSelection == true else { return (inherited ?? []) + [preview] }
            return (inherited ?? []) + [preview, NSAccessibilityCustomAction(name: "Toggle Task") { [weak self] in
                self?.livePreview?.toggleTaskAtSelection() ?? false
            }]
        }
        guard livePreview?.canToggleTaskAtSelection == true else { return inherited }
        return (inherited ?? []) + [NSAccessibilityCustomAction(name: "Toggle Task") { [weak self] in
            self?.livePreview?.toggleTaskAtSelection() ?? false
        }]
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        // Never steal key events while an IME composition (marked text) is active.
        guard !hasMarkedText() else {
            return super.performKeyEquivalent(with: event)
        }

        if event.keyCode == 36 || event.keyCode == 76,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.option, .command],
           let livePreview {
            if let image = livePreview.selectedAttachment, let onOpenLink {
                openAtInsertionPoint(image.href, using: onOpenLink)
                return true
            }
            // Inside a link, open the link. Elsewhere on the line, toggle its task.
            if previewSelectedModel() { return true }
            if livePreview.toggleTaskAtSelection() { return true }
        }

        guard let action = EditorShortcutMatcher.match(
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode,
            modifiers: event.modifierFlags
        ) else {
            return super.performKeyEquivalent(with: event)
        }

        switch action {
        case .save:
            onSaveShortcut?()
            return true
        case .returnToReader:
            onReturnToReaderShortcut?()
            return true
        case .format(let command):
            guard isEditable else { return false }
            _ = applyMarkdownCommand(command)
            return true
        }
    }
}

// MARK: - Hoisted Editor Undo & Text View Controller

/// Owns the persistent `UndoManager` and TextKit 2 `MarkdownSourceTextView` across
/// `EditorPane` mode transitions (normal editing ↔ conflict merge ↔ conflict diff)
/// so undo/redo history survives view swaps and Diff-mode hunk merges remain genuinely undoable.
/// Undo history is cleared only when `documentID` or `undoResetRevision` changes.
@MainActor
public final class EditorUndoController {
    /// Per-editor `UndoManager` isolated from unrelated controls in the window.
    public let undoManager = UndoManager()
    let lineIndexCache = EditorLineIndexCache()

    /// Persistent TextKit 2 source text view reused across normal and conflict bridges.
    public private(set) var textView: MarkdownSourceTextView?

    var lastDocumentID: String?
    var lastUndoResetRevision: Int = -1
    var lastStyleSignature: EditorTextViewBridge.StyleSignature?

    /// Exact LF-normalized contiguous UTF-8 text last synchronized between `textView` and SwiftUI.
    var lastSynchronizedText: String?
    /// Monotonic count of character-editing passes observed on `textView.textStorage`.
    var textStorageMutationGeneration: UInt64 = 0
    /// `textStorageMutationGeneration` at the time `lastSynchronizedText` was recorded.
    var lastSynchronizedMutationGeneration: UInt64 = 0

    weak var activeCoordinator: EditorTextViewBridge.Coordinator?
    var onDetachedUndoRedo: ((_ text: String, _ selection: EditorSelection) -> Void)?

    private var undoObservers: [NSObjectProtocol] = []
    private var storageObserver: NSObjectProtocol?
    private weak var observedTextStorage: NSTextStorage?
    private var lastEdit: (range: NSRange, delta: Int)?

    public init() {
        installUndoObservers()
    }

    isolated deinit {
        for observer in undoObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let storageObserver {
            NotificationCenter.default.removeObserver(storageObserver)
        }
    }

    private func installUndoObservers() {
        // TextKit 2 `NSTextView` mutates `NSTextStorage` during `UndoManager.undo()` and
        // `redo()` without invoking `didChangeText()` or `NSTextViewDelegate.textDidChange(_:)`.
        // Observing the hoisted `UndoManager` synchronously keeps SwiftUI bindings aligned
        // both when mounted in a bridge and when detached (e.g. Side-by-Side Diff mode).
        let center = NotificationCenter.default
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            let observer = center.addObserver(
                forName: name,
                object: undoManager,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleUndoOrRedoNotification()
                }
            }
            undoObservers.append(observer)
        }
    }

    private func handleUndoOrRedoNotification() {
        textView?.closeSuggestions()
        if let coordinator = activeCoordinator {
            coordinator.syncTextAndSelectionToParentIfNeeded()
            return
        }
        guard let textView,
              !textView.hasMarkedText() else {
            return
        }
        let updatedText = textAfterEditing(in: textView)
        let updatedSelection = EditorSelection(textView.selectedRange())
        recordSynchronizedText(updatedText)
        onDetachedUndoRedo?(updatedText, updatedSelection)
    }

    func observeTextStorage(of view: MarkdownSourceTextView) {
        let storage = view.textStorage
        guard observedTextStorage !== storage else { return }

        if let storageObserver {
            NotificationCenter.default.removeObserver(storageObserver)
            self.storageObserver = nil
        }
        observedTextStorage = storage
        guard let storage else { return }

        storageObserver = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: storage,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      let observed = self.observedTextStorage,
                      observed.editedMask.contains(.editedCharacters) else {
                    return
                }
                self.textStorageMutationGeneration &+= 1
                self.lastEdit = (observed.editedRange, observed.changeInLength)
            }
        }
    }

    func ensureTextView(
        accessibilityLabel: String,
        themeSnapshot: ResolvedThemeSnapshot
    ) -> MarkdownSourceTextView {
        if let existing = textView {
            existing.fallbackUndoManager = undoManager
            if existing.accessibilityLabel() != accessibilityLabel {
                existing.setAccessibilityLabel(accessibilityLabel)
            }
            observeTextStorage(of: existing)
            return existing
        }

        let created = MarkdownSourceTextView.makeTextKit2Editor(accessibilityLabel: accessibilityLabel)
        created.fallbackUndoManager = undoManager
        created.applyThemeSnapshot(themeSnapshot, restyleStorage: false)
        textView = created
        observeTextStorage(of: created)
        return created
    }

    func attach(
        coordinator: EditorTextViewBridge.Coordinator,
        to scrollView: NSScrollView,
        accessibilityLabel: String,
        isEditable: Bool,
        themeSnapshot: ResolvedThemeSnapshot
    ) -> MarkdownSourceTextView {
        let view = ensureTextView(accessibilityLabel: accessibilityLabel, themeSnapshot: themeSnapshot)
        view.delegate = coordinator
        view.isEditable = isEditable

        if view.enclosingScrollView !== scrollView {
            if let oldScroll = view.enclosingScrollView, oldScroll.documentView === view {
                oldScroll.documentView = nil
            }
            scrollView.documentView = view
            if scrollView.contentSize.width > 0 {
                view.frame.size.width = scrollView.contentSize.width
            }
        }

        activeCoordinator = coordinator
        return view
    }

    func detach(coordinator: EditorTextViewBridge.Coordinator, from scrollView: NSScrollView) {
        guard activeCoordinator === coordinator else { return }
        // Detach from scroll view before clearing delegate so `textView.window` becomes nil
        // and `textView.undoManager` falls back directly to `undoManager` rather than `NSWindow`.
        if let view = textView, scrollView.documentView === view {
            scrollView.documentView = nil
        }
        textView?.pendingFocus = nil
        textView?.delegate = nil
        textView?.onOpenLink = nil
        textView?.onSaveShortcut = nil
        textView?.onReturnToReaderShortcut = nil
        activeCoordinator = nil
    }

    /// AppKit backs large notes with a non-contiguous NSString. Reading it
    /// one scalar at a time for every key press dominates the cost of typing.
    /// Apply a single verified storage edit to the existing UTF-8 snapshot.
    /// Multi-step edits (including IME composition) use a fresh snapshot.
    func textAfterEditing(in view: MarkdownSourceTextView) -> String {
        guard let storage = view.textStorage, storage === observedTextStorage else { return view.string }
        let text = storage.mutableString
        if let edit = lastEdit, let previous = lastSynchronizedText,
           lastSynchronizedMutationGeneration &+ 1 == textStorageMutationGeneration,
           edit.range.location != NSNotFound, NSMaxRange(edit.range) <= text.length,
           edit.range.length >= edit.delta, previous.utf16.count + edit.delta == text.length {
            let oldRange = NSRange(location: edit.range.location, length: edit.range.length - edit.delta)
            if let bounds = Range(oldRange, in: previous) {
                let replacement = text.substring(with: edit.range)
                var updated = previous
                updated.replaceSubrange(bounds, with: replacement)
                lineIndexCache.applyEdit(to: previous, range: oldRange, replacement: replacement, result: updated)
                return updated
            }
        }

        guard text.length > 0 else { return "" }
        let units = [unichar](unsafeUninitializedCapacity: text.length) { buffer, count in
            text.getCharacters(buffer.baseAddress!, range: NSRange(location: 0, length: text.length))
            count = text.length
        }
        return String(decoding: units, as: UTF16.self)
    }

    func recordSynchronizedText(_ text: String) {
        lastEdit = nil
        lastSynchronizedText = text
        lastSynchronizedMutationGeneration = textStorageMutationGeneration
    }

    func isEchoText(
        _ incomingText: String,
        documentID: String,
        undoResetRevision: Int
    ) -> Bool {
        guard observedTextStorage != nil,
              lastDocumentID == documentID,
              lastUndoResetRevision == undoResetRevision,
              lastSynchronizedMutationGeneration == textStorageMutationGeneration,
              let lastText = lastSynchronizedText else {
            return false
        }
        return EditorTextComparison.isFastSameString(lastText, incomingText)
    }

    /// Merge only into the document that produced the diff. Never replace a newer
    /// draft, reset history, or interrupt composition to force a merge through.
    func mergeDiskChange(
        currentText: String,
        to merged: String,
        selection: EditorSelection,
        documentID: String,
        undoResetRevision: Int
    ) -> EditorSelection? {
        guard lastDocumentID == documentID,
              lastUndoResetRevision == undoResetRevision,
              let view = textView, view.isEditable, !view.hasMarkedText(),
              undoManager.isUndoRegistrationEnabled, !undoManager.isUndoing, !undoManager.isRedoing,
              EditorTextComparison.isExactUTF8Equal(view.string, EditorSourceNormalizer.normalizeToLF(currentText))
        else { return nil }

        let coordinator = activeCoordinator
        let previousFlag = coordinator?.isApplyingProgrammaticUpdate ?? false
        coordinator?.isApplyingProgrammaticUpdate = true
        defer { coordinator?.isApplyingProgrammaticUpdate = previousFlag }

        let remapped = EditorSourceChange(from: currentText, to: merged).remap(selection)
        guard view.applyExternalTextChangeUndoably(
            to: merged, selection: remapped, actionName: "Merge Disk Change"
        ) else { return nil }
        recordSynchronizedText(merged)
        return remapped
    }

    /// Resets the undo stack and backing text view if `documentID` or `undoResetRevision` changed,
    /// including while detached in Side-by-Side Diff mode.
    func resetIfNeeded(
        documentID: String,
        undoResetRevision: Int,
        text: String,
        selection: EditorSelection
    ) {
        guard lastDocumentID != documentID || lastUndoResetRevision != undoResetRevision else {
            return
        }
        let sameDocument = lastDocumentID == documentID
        lastDocumentID = documentID
        lastUndoResetRevision = undoResetRevision

        guard let view = textView else {
            undoManager.removeAllActions()
            lastSynchronizedText = nil
            return
        }

        let coordinator = activeCoordinator
        let previousCoordinatorFlag = coordinator?.isApplyingProgrammaticUpdate ?? false
        coordinator?.isApplyingProgrammaticUpdate = true
        defer {
            coordinator?.isApplyingProgrammaticUpdate = previousCoordinatorFlag
        }

        if view.hasMarkedText() {
            view.unmarkText()
        }
        var normalized = EditorSourceNormalizer.normalizeToLF(text)
        normalized.makeContiguousUTF8()
        view.replaceDocumentTextWithoutUndo(
            normalized,
            selection: selection,
            clearUndoStack: true,
            preservingViewport: sameDocument
        )
        recordSynchronizedText(normalized)
    }
}

// MARK: - SwiftUI Bridge (Editable TextKit 2 Source Editor)

/// SwiftUI `NSViewRepresentable` bridging `MarkdownSourceTextView(usingTextLayoutManager: true)`.
public struct EditorTextViewBridge: NSViewRepresentable {
    @Binding public var text: String
    @Binding public var selection: EditorSelection
    public let documentID: String
    public let undoResetRevision: Int
    public let isEditable: Bool
    public let themeSnapshot: ResolvedThemeSnapshot
    public let previewDocument: LivePreviewDocument?
    public let onOpenLink: ((String) -> Void)?
    public let centerColumnWidth: Bool
    public let accessibilityLabel: String
    private let accessibilityHelp: String?
    public let pendingCommand: EditorCommandRequest?
    private let initialFocus: ((MarkdownSourceTextView) -> Void)?
    public let undoController: EditorUndoController?
    public let onCommandHandled: ((Int) -> Void)?
    public let onSaveShortcut: () -> Void
    public let onReturnToReaderShortcut: () -> Void

    public init(
        text: Binding<String>,
        selection: Binding<EditorSelection>,
        documentID: String,
        undoResetRevision: Int = 0,
        isEditable: Bool = true,
        themeSnapshot: ResolvedThemeSnapshot,
        previewDocument: LivePreviewDocument? = nil,
        onOpenLink: ((String) -> Void)? = nil,
        centerColumnWidth: Bool = true,
        accessibilityLabel: String = "Markdown source editor",
        accessibilityHelp: String? = nil,
        pendingCommand: EditorCommandRequest? = nil,
        initialFocus: ((MarkdownSourceTextView) -> Void)? = nil,
        undoController: EditorUndoController? = nil,
        onCommandHandled: ((Int) -> Void)? = nil,
        onSaveShortcut: @escaping () -> Void = {},
        onReturnToReaderShortcut: @escaping () -> Void = {}
    ) {
        self._text = text
        self._selection = selection
        self.documentID = documentID
        self.undoResetRevision = undoResetRevision
        self.isEditable = isEditable
        self.themeSnapshot = themeSnapshot
        self.previewDocument = previewDocument
        self.onOpenLink = onOpenLink
        self.centerColumnWidth = centerColumnWidth
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityHelp = accessibilityHelp
        self.pendingCommand = pendingCommand
        self.initialFocus = initialFocus
        self.undoController = undoController
        self.onCommandHandled = onCommandHandled
        self.onSaveShortcut = onSaveShortcut
        self.onReturnToReaderShortcut = onReturnToReaderShortcut
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let appearance = NSAppearance(named: themeSnapshot.isDarkSurface ? .darkAqua : .aqua)
        let scrollView = makeNoteScrollView()
        scrollView.appearance = appearance
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = themeSnapshot.colors.readerBackground.nsColor

        let coordinator = context.coordinator
        let textView = coordinator.undoController.attach(
            coordinator: coordinator,
            to: scrollView,
            accessibilityLabel: accessibilityLabel,
            isEditable: isEditable,
            themeSnapshot: themeSnapshot
        )
        textView.appearance = appearance

        textView.onSaveShortcut = { [weak coordinator] in
            coordinator?.syncTextAndSelectionToParentIfNeeded()
            coordinator?.parent.onSaveShortcut()
        }
        textView.onReturnToReaderShortcut = { [weak coordinator] in
            coordinator?.syncTextAndSelectionToParentIfNeeded()
            coordinator?.parent.onReturnToReaderShortcut()
        }

        coordinator.scrollView = scrollView
        coordinator.textView = textView
        coordinator.installObservers()
        EditorCompletionController.configure(textView, source: isEditable && context.environment.isEnabled ? context.environment.completionSource : nil,
                                             document: documentID, theme: themeSnapshot)
        textView.writingHistory = context.environment.writingHistory
        EditorSuggestionController.configure(textView, source: isEditable && context.environment.isEnabled ? context.environment.suggestionSource : nil,
                                             document: documentID, theme: themeSnapshot)

        coordinator.syncInitialContent(
            text: text,
            selection: selection,
            documentID: documentID,
            undoResetRevision: undoResetRevision,
            themeSnapshot: themeSnapshot
        )
        coordinator.updateColumnInsets()
        if selection.location > 0 { textView.scrollRangeToVisible(textView.selectedRange()) }

        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self

        guard coordinator.undoController.activeCoordinator === coordinator, let textView = coordinator.textView else {
            return
        }

        let appearance = NSAppearance(named: themeSnapshot.isDarkSurface ? .darkAqua : .aqua)
        if scrollView.appearance?.name != appearance?.name {
            scrollView.appearance = appearance
        }
        if textView.appearance?.name != appearance?.name {
            textView.appearance = appearance
        }
        scrollView.backgroundColor = themeSnapshot.colors.readerBackground.nsColor

        textView.researchCovered = !context.environment.isEnabled
        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
        }
        if textView.accessibilityLabel() != accessibilityLabel {
            textView.setAccessibilityLabel(accessibilityLabel)
        }

        coordinator.syncPresentation(themeSnapshot)
        EditorCompletionController.configure(textView, source: isEditable && context.environment.isEnabled ? context.environment.completionSource : nil,
                                             document: documentID, theme: themeSnapshot)
        textView.writingHistory = context.environment.writingHistory
        EditorSuggestionController.configure(textView, source: isEditable && context.environment.isEnabled ? context.environment.suggestionSource : nil,
                                             document: documentID, theme: themeSnapshot)
        coordinator.updateColumnInsets()
        coordinator.syncExternalStateIfNeeded(
            incomingText: text,
            incomingSelection: selection,
            documentID: documentID,
            undoResetRevision: undoResetRevision
        )
        // Live and Source share the view. Apply history after both the target
        // layout and the selection (which can scroll the caret) are installed.
        let restore = textView.pendingHistoryRestore
        textView.pendingHistoryRestore = nil
        restore?()
        textView.pendingFocus = initialFocus
        coordinator.handlePendingCommandIfNeeded(pendingCommand)
    }

    public static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.dismantle(from: scrollView)
    }

    struct StyleSignature: Equatable {
        let theme: ResolvedThemeSnapshot
        let preview: LivePreviewDocument?
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        public var parent: EditorTextViewBridge
        public weak var scrollView: NSScrollView?
        public weak var textView: MarkdownSourceTextView?

        let undoController: EditorUndoController

        /// Per-editor `UndoManager` isolated from unrelated controls in the window.
        public var editorUndoManager: UndoManager {
            undoController.undoManager
        }

        var lastHandledCommandID: Int
        var isApplyingProgrammaticUpdate = false
        private var isPublishingNativeEdit = false
        var isDismantled = false

        private var frameObserver: NSObjectProtocol?

        public init(_ parent: EditorTextViewBridge) {
            self.parent = parent
            self.undoController = parent.undoController ?? EditorUndoController()
            // Seed from any pre-existing command token so newly mounted bridges never replay
            // a toolbar command that already targeted an earlier bridge instance.
            self.lastHandledCommandID = parent.pendingCommand?.id ?? -1
            super.init()
        }

        isolated deinit {
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
            }
        }

        func dismantle(from scrollView: NSScrollView) {
            if undoController.activeCoordinator === self { textView?.closeSuggestions() }
            isDismantled = true
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
                self.frameObserver = nil
            }
            undoController.detach(coordinator: self, from: scrollView)
        }

        func installObservers() {
            guard let scrollView else { return }
            scrollView.postsFrameChangedNotifications = true
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateColumnInsets()
                    self?.textView?.keepInsertionVisibleAfterResize()
                }
            }
        }

        func syncPresentation(_ theme: ResolvedThemeSnapshot) {
            guard let textView else { return }
            let signature = StyleSignature(theme: theme, preview: parent.previewDocument)
            if !textView.hasMarkedText(), undoController.lastStyleSignature != signature {
                undoController.lastStyleSignature = signature
                textView.setPresentation(parent.previewDocument, theme: theme)
            }
            // The same view and theme can move between Source and conflict review.
            let help = parent.accessibilityHelp ?? (parent.previewDocument == nil
                ? MarkdownSourceTextView.sourceAccessibilityHelp : MarkdownSourceTextView.livePreviewAccessibilityHelp)
            if textView.accessibilityHelp() != help { textView.setAccessibilityHelp(help) }
            if parent.onOpenLink == nil {
                textView.onOpenLink = nil
            } else {
                textView.onOpenLink = { [weak self] href in self?.parent.onOpenLink?(href) }
            }
        }

        func syncInitialContent(
            text: String,
            selection: EditorSelection,
            documentID: String,
            undoResetRevision: Int,
            themeSnapshot: ResolvedThemeSnapshot
        ) {
            guard let textView else { return }

            syncPresentation(themeSnapshot)
            let requiresFullReset = undoController.lastDocumentID != documentID
                || undoController.lastUndoResetRevision != undoResetRevision

            if requiresFullReset {
                isApplyingProgrammaticUpdate = true
                defer { isApplyingProgrammaticUpdate = false }

                undoController.lastDocumentID = documentID
                undoController.lastUndoResetRevision = undoResetRevision

                var normalized = EditorSourceNormalizer.normalizeToLF(text)
                normalized.makeContiguousUTF8()
                textView.replaceDocumentTextWithoutUndo(
                    normalized,
                    selection: selection,
                    clearUndoStack: true
                )
                undoController.recordSynchronizedText(normalized)
                return
            }

            // Re-mounting the same document with the same undo revision (e.g. Normal ↔ Conflict
            // or Merge ↔ Diff): keep the existing text storage and undo stack intact.
            syncExternalStateIfNeeded(
                incomingText: text,
                incomingSelection: selection,
                documentID: documentID,
                undoResetRevision: undoResetRevision
            )
        }

        func syncExternalStateIfNeeded(
            incomingText: String,
            incomingSelection: EditorSelection,
            documentID: String,
            undoResetRevision: Int
        ) {
            guard let textView else { return }

            let isDocumentSwitch = undoController.lastDocumentID != documentID
            let isExplicitUndoReset = undoController.lastUndoResetRevision != undoResetRevision

            // SwiftUI can reenter updateNSView from a text or selection binding
            // setter with the previous value. Don't undo the keystroke AppKit
            // is still delivering. Explicit replacements still take priority.
            if (isPublishingNativeEdit || textView.hasMarkedText()) && !isDocumentSwitch && !isExplicitUndoReset {
                return
            }

            // O(1) echo fast path: skip normalization, `textView.string` bridging copy, and full-doc
            // UTF-8 byte comparison when `incomingText` is the exact value we already synchronized.
            if !isDocumentSwitch && !isExplicitUndoReset
                && undoController.isEchoText(
                    incomingText,
                    documentID: documentID,
                    undoResetRevision: undoResetRevision
                ), let lastText = undoController.lastSynchronizedText {
                applyExternalSelection(incomingSelection, in: lastText, to: textView)
                return
            }

            if isDocumentSwitch || isExplicitUndoReset {
                undoController.resetIfNeeded(
                    documentID: documentID,
                    undoResetRevision: undoResetRevision,
                    text: incomingText,
                    selection: incomingSelection
                )
                return
            }

            var normalizedIncoming = EditorSourceNormalizer.normalizeToLF(incomingText)
            normalizedIncoming.makeContiguousUTF8()

            let currentText = textView.string
            if !SourceTextCodec.utf8BytesEqual(currentText, normalizedIncoming) {
                isApplyingProgrammaticUpdate = true
                defer { isApplyingProgrammaticUpdate = false }

                guard textView.applyExternalTextChangeUndoably(
                    to: normalizedIncoming,
                    selection: incomingSelection,
                    actionName: "Edit Text"
                ) else { return }
                undoController.recordSynchronizedText(normalizedIncoming)
                return
            }

            undoController.recordSynchronizedText(normalizedIncoming)
            applyExternalSelection(incomingSelection, in: normalizedIncoming, to: textView)
        }

        private func applyExternalSelection(
            _ selection: EditorSelection, in text: String, to textView: MarkdownSourceTextView
        ) {
            // AppKit moves the caret on mouse-down but publishes the selection on mouse-up.
            // A SwiftUI update during tracking can echo the old caret and reveal the wrong line.
            guard selection.nsRange != textView.selectionAtMouseDown else { return }
            let currentRange = textView.selectedRange()
            // Clamping scans the text, so skip it when the caret is already in place.
            guard currentRange != selection.nsRange else { return }
            let safeSelection = selection.clamped(to: text).nsRange
            guard currentRange != safeSelection else { return }
            isApplyingProgrammaticUpdate = true
            defer { isApplyingProgrammaticUpdate = false }

            textView.setSelectedRange(safeSelection)
            textView.scrollRangeToVisible(safeSelection)
        }

        func handlePendingCommandIfNeeded(_ request: EditorCommandRequest?) {
            guard let request, request.id != lastHandledCommandID else {
                return
            }
            lastHandledCommandID = request.id
            let requestID = request.id
            let command = request.command
            let documentID = parent.documentID
            let revision = parent.undoResetRevision
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          !self.isDismantled,
                          self.parent.documentID == documentID, self.parent.undoResetRevision == revision,
                          self.undoController.activeCoordinator === self,
                          let textView = self.textView else {
                        return
                    }
                    if let window = textView.window, window.firstResponder !== textView {
                        window.makeFirstResponder(textView)
                    }
                    _ = textView.applyMarkdownCommand(command)
                    self.parent.onCommandHandled?(requestID)
                }
            }
        }

        func updateColumnInsets() {
            guard let scrollView, let textView else { return }
            let viewportWidth = scrollView.contentSize.width
            guard viewportWidth > 80 else { return }

            let horizontalPadding: CGFloat
            if parent.centerColumnWidth {
                let desiredColumnWidth = CGFloat(parent.themeSnapshot.typography.layoutWidth)
                horizontalPadding = max(28, floor((viewportWidth - desiredColumnWidth) / 2))
            } else {
                horizontalPadding = 16
            }

            let newInset = NSSize(width: horizontalPadding, height: parent.centerColumnWidth ? 28 : 16)
            if abs(textView.textContainerInset.width - newInset.width) > 0.5
                || abs(textView.textContainerInset.height - newInset.height) > 0.5 {
                // The vertical scroller can appear after the first layout.
                // Recentering the column then changes TextKit's height estimates
                // above the viewport, even if the user hasn't scrolled again.
                let position = textView.hasMarkedText() ? nil : MarkdownViewport.capture(in: textView)
                textView.textContainerInset = newInset
                position?.restore(in: textView)
                textView.suggestion?.reposition()
            }

            // A visible suggestion can need lines past the end of the note.
            let viewportHeight = max(scrollView.contentSize.height, textView.dictationPreview?.requiredHeight ?? textView.suggestion?.requiredHeight ?? 0)
            if abs(textView.minSize.height - viewportHeight) > 1 {
                textView.minSize = NSSize(width: 0, height: max(0, viewportHeight))
            }
        }

        // MARK: NSTextViewDelegate

        public func undoManager(for view: NSTextView) -> UndoManager? {
            editorUndoManager
        }

        public func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            guard !textView.hasMarkedText() else {
                return true
            }
            guard let sourceView = textView as? MarkdownSourceTextView,
                  !sourceView.isNormalizingIncomingEdit,
                  let replacement = replacementString,
                  EditorSourceNormalizer.containsNonLFLineEndings(replacement) else {
                return true
            }

            _ = sourceView.insertPlainLFText(replacement, replacing: affectedCharRange, actionName: "Insert Text")
            return false
        }

        func syncTextAndSelectionToParentIfNeeded() {
            guard !isApplyingProgrammaticUpdate, !isPublishingNativeEdit,
                  let textView,
                  !textView.hasMarkedText() else {
                return
            }
            isPublishingNativeEdit = true
            defer { isPublishingNativeEdit = false }

            let updatedSelection = EditorSelection(textView.selectedRange())

            // Skip copying `textView.string` when no character edit occurred since the last sync
            // and the parent binding already holds that exact string buffer.
            if undoController.lastSynchronizedMutationGeneration == undoController.textStorageMutationGeneration,
               let lastText = undoController.lastSynchronizedText,
               EditorTextComparison.isFastSameString(parent.text, lastText) {
                if parent.selection != updatedSelection {
                    parent.selection = updatedSelection
                }
                return
            }

            let updatedText = undoController.textAfterEditing(in: textView)
            undoController.recordSynchronizedText(updatedText)

            if !EditorTextComparison.isExactUTF8Equal(parent.text, updatedText) {
                parent.text = updatedText
            }
            if parent.selection != updatedSelection {
                parent.selection = updatedSelection
            }
        }

        public func textDidChange(_ notification: Notification) {
            textView?.modelHint?.refresh()
            syncTextAndSelectionToParentIfNeeded()
            if isApplyingProgrammaticUpdate { textView?.closeSuggestions() }
            else if let text = undoController.lastSynchronizedText {
                textView?.dictationPreview?.close()
                if textView?.completion?.changed(text) == true {
                    textView?.suggestion?.close()
                } else {
                    textView?.suggestion?.changed()
                }
            }
        }

        public func textViewDidChangeSelection(_ notification: Notification) {
            textView?.completion?.selectionChanged()
            textView?.suggestion?.selectionChanged()
            if let textView {
                let reveal = textView.window?.firstResponder === textView || textView.enclosingScrollView?.isFindBarVisible == true
                textView.livePreview?.selectionDidChange(focused: reveal)
                textView.folding?.resumeSync()
                textView.modelHint?.refresh()
            }
            guard !isApplyingProgrammaticUpdate, !isPublishingNativeEdit,
                  !editorUndoManager.isUndoing,
                  !editorUndoManager.isRedoing,
                  let textView,
                  !textView.hasMarkedText() else {
                return
            }
            let updatedSelection = EditorSelection(textView.selectedRange())
            if parent.selection != updatedSelection {
                isPublishingNativeEdit = true
                defer { isPublishingNativeEdit = false }
                parent.selection = updatedSelection
            }
        }
    }
}

// MARK: - Read-Only TextKit 2 Source View (For Side-by-Side Conflict "On Disk" Pane)

/// Read-only, selectable TextKit 2 source view matching `EditorTextViewBridge` typography and theme.
struct EditorReadOnlySourceView: NSViewRepresentable {
    let text: String
    let themeSnapshot: ResolvedThemeSnapshot
    let accessibilityLabel: String

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = themeSnapshot.colors.readerBackground.nsColor

        let textView = MarkdownSourceTextView.makeTextKit2Editor(accessibilityLabel: accessibilityLabel)
        textView.isEditable = false
        textView.allowsUndo = false
        textView.textContainerInset = NSSize(width: 16, height: 16)
        textView.setAccessibilityHelp("Saved file, read-only. Select text to copy into your version.")
        textView.applyThemeSnapshot(themeSnapshot, restyleStorage: false)

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.syncIfNeeded(
            text: text,
            themeSnapshot: themeSnapshot,
            accessibilityLabel: accessibilityLabel
        )
    }

    @MainActor
    final class Coordinator {
        weak var scrollView: NSScrollView?
        weak var textView: MarkdownSourceTextView?
        var lastStyleSignature: EditorTextViewBridge.StyleSignature?
        var lastRawText: String?
        var lastText: String?

        func syncIfNeeded(
            text: String,
            themeSnapshot: ResolvedThemeSnapshot,
            accessibilityLabel: String
        ) {
            guard let textView else { return }

            scrollView?.backgroundColor = themeSnapshot.colors.readerBackground.nsColor
            if textView.accessibilityLabel() != accessibilityLabel {
                textView.setAccessibilityLabel(accessibilityLabel)
            }

            let styleSignature = EditorTextViewBridge.StyleSignature(theme: themeSnapshot, preview: nil)
            let styleChanged = lastStyleSignature != styleSignature

            if let lastRawText, EditorTextComparison.isFastSameString(lastRawText, text) {
                if styleChanged {
                    lastStyleSignature = styleSignature
                    textView.applyThemeSnapshot(themeSnapshot, restyleStorage: true)
                }
                return
            }

            let normalized = EditorSourceNormalizer.normalizeToLF(text)
            let textChanged = lastText.map { !EditorTextComparison.isExactUTF8Equal($0, normalized) } ?? true

            if styleChanged {
                lastStyleSignature = styleSignature
                textView.applyThemeSnapshot(themeSnapshot, restyleStorage: !textChanged)
            }

            lastRawText = text
            if textChanged {
                lastText = normalized
                let savedSelection = textView.selectedRange()
                textView.replaceDocumentTextWithoutUndo(
                    normalized,
                    selection: EditorSelection(savedSelection),
                    clearUndoStack: true
                )
            }
        }
    }
}
