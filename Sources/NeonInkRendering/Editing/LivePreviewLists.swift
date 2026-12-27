import AppKit
import Markdown
import NeonInkCore

/// Reads the list around an indented line so Live can tell nested items from code.
/// Only the block that TextKit asks for is parsed. Everything else stays untouched.
@MainActor
final class LivePreviewLists {
    enum Context: Equatable {
        /// Literal text, including code inside a list item.
        case code
        /// The first line of an item, and how many items enclose it.
        case item(parents: Int)
        /// Continued text. A marker here doesn't start a new block.
        case text(parents: Int)
        case heading(parents: Int)
    }

    private struct Block {
        var range: NSRange
        /// Keyed by the line’s distance from the start of the block.
        let lines: [Int: Context]
    }

    /// Bounds a parse on the main thread. A longer run keeps the line-local rule.
    static let limit = 64 * 1024
    private var blocks: [Block] = []
    /// Lines already searched without finding a place to start. Scrolling a very
    /// long list in either direction then skips them instead of searching again.
    private var barren = NSRange(location: 0, length: 0)
    private(set) var parseCount = 0
    private(set) var searchedLines = 0

    func reset() {
        blocks.removeAll()
        barren.length = 0
    }

    /// Returns nil when the line has no useful context and should be read alone.
    func context(at line: NSRange, in text: NSString, isFenced: (Int) -> Bool) -> Context? {
        guard line.length > 0, Self.isIndented(line.location, in: text) else { return nil }
        guard let block = block(at: line, in: text, isFenced: isFenced) else { return nil }
        return block.lines[line.location - block.range.location]
    }

    static func isIndented(_ offset: Int, in text: NSString) -> Bool {
        offset < text.length && [9, 32].contains(text.character(at: offset))
    }

    private func index(after offset: Int) -> Int {
        var low = 0, high = blocks.count
        while low < high {
            let mid = (low + high) / 2
            if blocks[mid].range.location <= offset { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func block(at line: NSRange, in text: NSString, isFenced: (Int) -> Bool) -> Block? {
        let next = index(after: line.location)
        if next > 0, NSLocationInRange(line.location, blocks[next - 1].range) { return blocks[next - 1] }
        guard let start = start(of: line, in: text, isFenced: isFenced),
              let end = end(from: start, containing: line, in: text, isFenced: isFenced) else { return nil }
        let range = NSRange(location: start, length: end - start)
        let block = Block(range: range, lines: parse(text.substring(with: range)))
        blocks.insert(block, at: next)
        return block
    }

    /// A line which can begin a block without looking at the text above it.
    /// Nothing indented by less than two columns can continue a list item.
    private static func startsBlock(_ line: NSRange, after previous: NSRange?, in text: NSString) -> Bool {
        var cursor = line.location
        let end = NSMaxRange(line)
        if cursor < end, text.character(at: cursor) == 32 { cursor += 1 }
        guard cursor < end, ![9, 10, 13, 32].contains(text.character(at: cursor)) else { return false }
        guard let previous, !isBlank(previous, in: text) else { return true }
        let first = text.character(at: cursor)
        let next = cursor + 1 < end ? text.character(at: cursor + 1) : 10
        if [42, 43, 45].contains(first), next == 9 || next == 32 {
            // An empty item can't interrupt a paragraph.
            return !isBlank(NSRange(location: cursor + 1, length: end - cursor - 1), in: text)
        }
        guard first == 35 else { return false }
        while cursor < end, text.character(at: cursor) == 35 { cursor += 1 }
        return cursor < end && [9, 32].contains(text.character(at: cursor)) && cursor - line.location <= 7
    }

    private static func isBlank(_ line: NSRange, in text: NSString) -> Bool {
        (line.location..<NSMaxRange(line)).allSatisfy { [9, 10, 13, 32].contains(text.character(at: $0)) }
    }

    private func start(of line: NSRange, in text: NSString, isFenced: (Int) -> Bool) -> Int? {
        var current = line
        var searched = NSRange(location: line.location, length: 0)
        defer {
            if searched.length > 0 {
                let touches = searched.location <= NSMaxRange(barren) && barren.location <= NSMaxRange(searched)
                barren = barren.length > 0 && touches ? NSUnionRange(barren, searched) : searched
            }
        }
        while line.location - current.location <= Self.limit {
            if NSLocationInRange(current.location, barren), barren.location < current.location {
                current = text.paragraphRange(for: NSRange(location: barren.location, length: 0))
                searched = NSUnionRange(searched, NSRange(location: current.location, length: NSMaxRange(line) - current.location))
                continue
            }
            searchedLines += 1
            let previous = current.location > 0 ? text.paragraphRange(for: NSRange(location: current.location - 1, length: 0)) : nil
            if previous == nil || Self.startsBlock(current, after: previous, in: text), !isFenced(current.location) {
                return current.location
            }
            guard let previous else { return nil }
            searched = NSRange(location: current.location, length: NSMaxRange(line) - current.location)
            current = previous
        }
        return nil
    }

    private func end(from start: Int, containing line: NSRange, in text: NSString, isFenced: (Int) -> Bool) -> Int? {
        var previous = text.paragraphRange(for: NSRange(location: start, length: 0))
        while NSMaxRange(previous) < text.length {
            let next = text.paragraphRange(for: NSRange(location: NSMaxRange(previous), length: 0))
            if next.location > line.location, Self.startsBlock(next, after: previous, in: text), !isFenced(next.location) { break }
            guard NSMaxRange(next) - start <= Self.limit else {
                return next.location > line.location ? next.location : nil
            }
            previous = next
        }
        return NSMaxRange(previous) - start <= Self.limit ? NSMaxRange(previous) : nil
    }

    private func parse(_ source: String) -> [Int: Context] {
        parseCount += 1
        // cmark counts LF, CR and CRLF. TextKit also breaks at a Unicode
        // paragraph separator, which leaves that line without a context.
        var starts = [0]
        var offset = 0
        var carriageReturn = false
        for unit in source.utf16 {
            offset += 1
            if unit == 10, carriageReturn { starts[starts.count - 1] = offset }
            else if unit == 10 || unit == 13 { starts.append(offset) }
            carriageReturn = unit == 13
        }
        var result: [Int: Context] = [:]
        func mark(_ node: any Markup, _ context: Context, firstLineOnly: Bool = false) {
            guard let range = node.range, range.lowerBound.line >= 1 else { return }
            let last = firstLineOnly ? range.lowerBound.line : max(range.lowerBound.line, range.upperBound.line)
            for line in range.lowerBound.line...last where line <= starts.count { result[starts[line - 1]] = context }
        }
        func visit(_ node: any Markup, lists: Int) {
            for child in node.children {
                switch child {
                case let list as any ListItemContainer:
                    for item in list.listItems {
                        visit(item, lists: lists + 1)
                        // Compact items share a line. The outermost marker,
                        // written last, decides where that line begins.
                        mark(item, .item(parents: lists), firstLineOnly: true)
                    }
                case is CodeBlock: mark(child, .code)
                case is Heading: mark(child, .heading(parents: lists))
                case is Paragraph: mark(child, .text(parents: lists))
                case is BlockQuote: visit(child, lists: lists)
                // Rules and HTML in a list aren't code either.
                default: if lists > 0 { mark(child, .text(parents: lists)) }
                }
            }
        }
        visit(Document(parsing: source, options: [.disableSmartOpts]), lists: 0)
        return result
    }

    /// Changing a marker or indentation can restyle the lines below it. Returns
    /// only the span whose meaning changed. Ordinary typing returns nil.
    func didEdit(_ text: NSString, range: NSRange, delta: Int, isFenced: (Int) -> Bool) -> NSRange? {
        barren.length = 0
        guard !blocks.isEmpty else { return nil }
        let lines = text.paragraphRange(for: range)
        let oldEnd = NSMaxRange(range) - delta
        // Include a block starting right after the edited lines. A blank line
        // above it may just have become text.
        let oldLinesEnd = NSMaxRange(lines) - delta
        var before: [Block] = []
        var kept: [Block] = []
        for var block in blocks {
            if NSMaxRange(block.range) < range.location {
                kept.append(block)
            } else if block.range.location > max(oldEnd, oldLinesEnd) {
                block.range.location += delta
                kept.append(block)
            } else { before.append(block) }
        }
        blocks = kept
        guard range.length < text.length else {
            blocks.removeAll()
            return nil
        }
        var changed: NSRange?
        for old in before {
            // Lines inside the edit are laid out again by TextKit.
            let below = max(old.range.location + delta, NSMaxRange(lines))
            let above = min(lines.location, NSMaxRange(old.range))
            for (first, end, shift) in [(old.range.location, above, 0), (below, min(text.length, NSMaxRange(old.range) + delta), delta)] {
                var cursor = first
                while cursor < end {
                    let line = text.paragraphRange(for: NSRange(location: cursor, length: 0))
                    if Self.isIndented(line.location, in: text),
                       context(at: line, in: text, isFenced: isFenced) != old.lines[line.location - shift - old.range.location] {
                        changed = changed.map { NSUnionRange($0, line) } ?? line
                    }
                    cursor = NSMaxRange(line)
                }
            }
        }
        return changed.map { NSUnionRange($0, lines) }
    }
}
