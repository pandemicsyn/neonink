import AppKit
import NeonInkCore
import NeonInkRendering

/// Installed only while a body is hidden. Native storage keeps its height
/// estimation and hit testing, and Live still supplies every visible paragraph.
@MainActor
final class LiveFoldFilter: NSObject, @MainActor NSTextContentStorageDelegate {
    struct Body {
        let id: MarkdownFoldID?
        var label: Int
        var range: Range<Int>

        init(_ region: MarkdownFolds.Region) {
            id = region.id
            label = region.label.utf16.lowerBound
            range = region.body.utf16
        }

        init(range: Range<Int>) {
            id = nil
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
        return view?.livePreview?.textContentStorage(storage, textParagraphWith: range)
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
        view.needsDisplay = true
        // Text can move under a pointer that stays still.
        view.modelHint?.refresh()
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
