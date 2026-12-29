import AppKit
import NeonInkCore
import NeonInkRendering

/// Installed only while a body is hidden. Native storage keeps its height
/// estimation and hit testing, and Live still supplies every visible paragraph.
@MainActor
final class LiveFoldFilter: NSObject, @MainActor NSTextContentStorageDelegate {
    struct Body {
        let id: MarkdownFoldID?
        let kind: MarkdownFolds.Region.Kind?
        var label: Int
        var range: Range<Int>

        init(_ region: MarkdownFolds.Region) {
            id = region.id
            kind = region.kind
            label = region.label.utf16.lowerBound
            range = region.body.utf16
        }

        init(range: Range<Int>) {
            id = nil
            kind = nil
            label = max(0, range.lowerBound - 1)
            self.range = range
        }
    }

    // A single contiguous body beside the caret is the most expensive
    // distribution. Bound the union so scrolling can never exceed that case.
    static let limit = 3000
    private weak var view: MarkdownSourceTextView?
    private var observer: NSObjectProtocol?
    private(set) var bodies: [Body] = []
    private(set) var map = LiveFoldMap([])
    var hidden: [Range<Int>] { map.hidden }
    var onOpen: ((Set<MarkdownFoldID>) -> Void)?

    init(_ view: MarkdownSourceTextView) { self.view = view }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func textContentStorage(_ storage: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        guard !map.contains(range.location) else { return nil }
        let paragraph = view?.livePreview?.textContentStorage(storage, textParagraphWith: range)
        guard range.length > 0, let text = storage.textStorage else { return paragraph }
        let before = spacing(before: range, in: text.mutableString)
        let after = range.location == reservedLabel ? SectionArrivalCue.reservedHeight : 0
        guard before > 0 || after > 0 else { return paragraph }
        let display = NSMutableAttributedString(attributedString: paragraph?.attributedString ?? text.attributedSubstring(from: range))
        let existing = display.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.paragraphSpacingBefore += before
        style.paragraphSpacing += after
        display.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: display.length))
        return NSTextParagraph(attributedString: display)
    }

    /// A folded heading without room beside it for Show Section.
    private(set) var reservedLabel: Int?

    func reserveSpace(at label: Int?) {
        guard reservedLabel != label else { return }
        let changed = [reservedLabel, label]
        reservedLabel = label
        for case let offset? in changed { refreshParagraph(at: offset) }
    }

    /// Folding also hides the blank lines at the end of a section. Give the next
    /// visible line that space back without adding anything to the note.
    private func spacing(before line: NSRange, in text: NSMutableString) -> CGFloat {
        guard line.location > 0, line.location < text.length, let span = map.span(endingAt: line.location),
              let size = view?.foldFontSize else { return 0 }
        let owner = bodies.first { $0.range.lowerBound == span.lowerBound }?.kind
        if let level = Self.headingLevel(line, in: text) {
            switch owner {
            case .heading(level): return size * 0.3
            case .heading: return size * 0.8
            case .listItem, nil: return size * 1.2
            }
        }
        // Items in the same list stay together.
        guard owner == .listItem, !Self.startsItem(line, in: text) else { return 0 }
        let last = text.paragraphRange(for: NSRange(location: line.location - 1, length: 0))
        return text.substring(with: last).allSatisfy(\.isWhitespace) ? size * 0.6 : 0
    }

    private static func headingLevel(_ line: NSRange, in text: NSMutableString) -> Int? {
        let content = text.substring(with: NSRange(location: line.location, length: min(line.length, 12))).drop(while: { $0 == " " })
        // Four columns make it code.
        guard text.substring(with: NSRange(location: line.location, length: min(line.length, 4))) != "    " else { return nil }
        let level = content.prefix(while: { $0 == "#" }).count
        if (1...6).contains(level) {
            let rest = content.dropFirst(level)
            return rest.isEmpty || rest.first?.isWhitespace == true ? level : nil
        }
        guard !content.isEmpty, NSMaxRange(line) < text.length else { return nil }
        let below = text.paragraphRange(for: NSRange(location: NSMaxRange(line), length: 0))
        guard below.length <= 256 else { return nil }
        let rule = text.substring(with: below).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mark = rule.first, mark == "=" || mark == "-", rule.allSatisfy({ $0 == mark }) else { return nil }
        return mark == "=" ? 1 : 2
    }

    private static func startsItem(_ line: NSRange, in text: NSMutableString) -> Bool {
        text.substring(with: NSRange(location: line.location, length: min(line.length, 64)))
            .range(of: #"^\s*(?:[-+*]|\d{1,9}[.)])\s"#, options: .regularExpression) != nil
    }

    /// Spacing belongs to the paragraph TextKit caches, so new layout alone keeps the old value.
    private func refreshParagraph(at offset: Int) {
        guard !map.contains(offset) else { return }
        refreshParagraphs(in: offset..<offset + 1)
    }

    private func refreshParagraphs(in span: Range<Int>) {
        guard let content = view?.textContentStorage, let storage = content.textStorage, span.lowerBound < storage.length else { return }
        let range = storage.mutableString.paragraphRange(for: NSRange(span.clamped(to: 0..<storage.length)))
        content.performEditingTransaction { storage.edited(.editedAttributes, range: range, changeInLength: 0) }
    }

    func textContentManager(_ manager: NSTextContentManager, shouldEnumerate element: NSTextElement,
                            options: NSTextContentManager.EnumerationOptions) -> Bool {
        guard let range = element.elementRange else { return true }
        return !map.contains(manager.offset(from: manager.documentRange.location, to: range.location))
    }

    private static func merged(_ bodies: [Body]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for body in bodies {
            if let last = result.last, last.upperBound >= body.range.lowerBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, body.range.upperBound)
            } else { result.append(body.range) }
        }
        return result
    }

    /// Count only newly requested projections, never during input. Stop as
    /// soon as the bound is exceeded, even for a multi-megabyte document.
    func fits(_ proposed: [Body]) -> Bool {
        guard let text = view?.textStorage?.mutableString else { return false }
        var count = 0
        for span in Self.merged(proposed) {
            guard span.upperBound <= text.length else { return false }
            var p = span.lowerBound
            while p < span.upperBound {
                count += 1
                if count > Self.limit { return false }
                p = NSMaxRange(text.paragraphRange(for: NSRange(location: p, length: 0)))
            }
        }
        return true
    }

    func install(_ proposed: [Body]) {
        guard let view, let content = view.textContentStorage, let layout = view.textLayoutManager else { return }
        let previous = hidden
        bodies = proposed
        map = LiveFoldMap(Self.merged(proposed))
        guard previous != hidden else { return }
        if hidden.isEmpty {
            detach()
        } else if observer == nil {
            content.delegate = self
            observer = NotificationCenter.default.addObserver(forName: NSTextStorage.willProcessEditingNotification, object: view.textStorage, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.shiftForEdit() }
            }
        }
        // Include the visible edges. Invalidating only skipped paragraphs
        // leaves the previous height estimate between the two neighbors.
        let edges = (previous + hidden).flatMap { [$0.lowerBound, $0.upperBound] }.sorted()
        for i in stride(from: 0, to: edges.count, by: 2) where edges[i] != edges[i + 1] {
            guard let start = content.location(content.documentRange.location, offsetBy: max(0, edges[i] - 1)),
                  let end = content.location(content.documentRange.location, offsetBy: min(view.textStorage?.length ?? 0, edges[i + 1] + 1)),
                  let changed = NSTextRange(location: start, end: end) else { continue }
            layout.invalidateLayout(for: changed)
        }
        // A paragraph requested while hidden is cached without its Live
        // styling, and the line below an open section still has its spacing.
        for span in previous where !hidden.contains(where: { $0.lowerBound <= span.lowerBound && $0.upperBound >= span.upperBound }) {
            refreshParagraphs(in: span.lowerBound..<span.upperBound + 1)
        }
        for span in hidden where !previous.contains(span) { refreshParagraph(at: span.upperBound) }
        if hidden.isEmpty { reserveSpace(at: nil) }
        view.needsDisplay = true
        // Text can move under a pointer that stays still.
        view.modelHint?.refresh()
        view.suggestion?.layoutChanged()
    }

    private func detach() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let content = view?.textContentStorage, content.delegate === self { content.delegate = view?.livePreview }
    }

    @discardableResult
    func reveal(_ range: NSRange, editing: Bool = false) -> Bool {
        guard let last = hidden.last else { return false }
        if editing, range.length == 0, range.location == last.upperBound, range.location == view?.textStorage?.length {
            return reveal(NSRange(location: last.upperBound - 1, length: 1))
        }
        guard range.location < last.upperBound else { return false }
        if range.length == 0, !map.contains(range.location), !(editing && map.contains(range.location + 1)) { return false }
        var opened = Set<MarkdownFoldID>()
        let kept = bodies.filter { body in
            let lower = editing ? max(0, body.range.lowerBound - 1) : body.range.lowerBound
            let hit = range.location < body.range.upperBound && (range.length == 0 ? range.location >= lower : NSMaxRange(range) > lower)
            if hit, let id = body.id { opened.insert(id) }
            return !hit
        }
        guard kept.count != bodies.count else { return false }
        install(kept)
        onOpen?(opened)
        return true
    }

    /// Includes composition and native Undo, which can bypass NSTextViewDelegate.
    private func shiftForEdit() {
        guard let storage = view?.textStorage, storage.editedMask.contains(.editedCharacters) else { return }
        let edit = storage.editedRange
        guard let last = hidden.last, edit.location < last.upperBound else { return }
        let delta = storage.changeInLength
        let oldEnd = NSMaxRange(edit) - delta
        if let label = reservedLabel, oldEnd <= label { reservedLabel = label + delta }
        var opened = Set<MarkdownFoldID>()
        bodies = bodies.compactMap { body in
            if edit.location >= body.range.upperBound { return body }
            guard oldEnd < body.range.lowerBound else {
                // Native Undo can mutate storage without an edit preflight.
                // Wait for NSTextView to finish the transaction before
                // invalidating the untouched paragraphs on either side.
                let start = max(0, min(edit.location, body.range.lowerBound) - 1)
                let end = min(storage.length, max(NSMaxRange(edit), body.range.upperBound + delta) + 1)
                view?.invalidateReopenedBodyAfterEdit(start..<end)
                if let id = body.id { opened.insert(id) }
                return nil
            }
            var shifted = body
            if oldEnd <= body.label { shifted.label += delta }
            shifted.range = (body.range.lowerBound + delta)..<(body.range.upperBound + delta)
            return shifted
        }
        map = LiveFoldMap(Self.merged(bodies))
        if hidden.isEmpty { detach() }
        if !opened.isEmpty { onOpen?(opened) }
    }
}
