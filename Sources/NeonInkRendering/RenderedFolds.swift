import AppKit
import MarkdownKit
import NeonInkCore

package struct RenderedFold: Sendable, Equatable {
    package let kind: MarkdownFolds.Region.Kind
    package let label: NSRange
    package let body: NSRange
}

/// Top-level blocks already have exact bounds. Inside a combined list or quote,
/// MarkdownKit emits a single string, sometimes without paragraph separators.
struct FoldMarkers {
    enum Event {
        case heading(Int), endHeading, item, compactItem(Int), body, endItem, quoteStart, quoteEnd
    }

    struct Block {
        let original: MarkdownNode
        let events: [Event]
    }

    let token = UUID().uuidString
    var blocks: [UUID: Block] = [:]
    var folds: [RenderedFold] = []
    var valid = true

    mutating func prepare(_ document: DocumentNode) -> DocumentNode {
        var roots = document.children
        for (i, node) in roots.enumerated() where node is ListNode || node is BlockQuoteNode {
            var events: [Event] = []
            let replacement = mark(node, events: &events)
            if !events.isEmpty {
                roots[i] = replacement
                blocks[replacement.id] = Block(original: node, events: events)
            }
        }
        return blocks.isEmpty ? document : DocumentNode(range: document.range, children: roots)
    }

    private func mark(_ node: MarkdownNode, events: inout [Event]) -> MarkdownNode {
        func marker(_ event: Event) -> TextNode {
            events.append(event)
            return TextNode(range: nil, text: token)
        }
        if let h = node as? HeaderNode {
            let start = marker(.heading(h.level))
            return HeaderNode(range: h.range, level: h.level, children: [start] + h.children + [marker(.endHeading)])
        }
        if let item = node as? ListItemNode {
            let nested = item.children.contains { $0 is ListNode }
            guard nested || item.children.contains(where: { $0 is HeaderNode || $0 is BlockQuoteNode }) else { return node }
            // MarkdownKit puts each compact marker on a separate line.
            // The first source line includes the innermost child as well.
            var depth = 0
            var first = item.children.first
            while let list = first as? ListNode {
                depth += 1
                first = list.children.first?.children.first
            }
            var children: [MarkdownNode] = [marker(depth > 0 ? .compactItem(depth) : .item)]
            for (i, child) in item.children.enumerated() {
                children.append(mark(child, events: &events))
                if nested && i == 0 && !(child is ListNode) { children.append(marker(.body)) }
            }
            children.append(marker(.endItem))
            return ListItemNode(range: item.range, checkbox: item.checkbox, children: children)
        }
        if let list = node as? ListNode {
            let children = list.children.map { mark($0, events: &events) }
            return ListNode(range: list.range, isOrdered: list.isOrdered, children: children)
        }
        if let quote = node as? BlockQuoteNode {
            let scoped = quote.children.contains { $0 is HeaderNode }
            var children: [MarkdownNode] = scoped ? [marker(.quoteStart)] : []
            for child in quote.children { children.append(mark(child, events: &events)) }
            if scoped { children.append(marker(.quoteEnd)) }
            return BlockQuoteNode(range: quote.range, children: children)
        }
        return node
    }

    func strip(_ events: [Event], from text: NSMutableAttributedString) -> [Int] {
        let string = text.string as NSString
        var cursor = 0, deleted = 0
        var offsets: [Int] = []
        var ranges: [NSRange] = []
        for event in events {
            var range = string.range(of: token, options: .literal, range: NSRange(location: cursor, length: string.length - cursor))
            guard range.location != NSNotFound else { break }
            offsets.append(range.location - deleted)
            // MarkdownKit emits one newline per quote child, including the sentinel.
            switch event {
            case .quoteStart, .quoteEnd:
                if NSMaxRange(range) < string.length, string.character(at: NSMaxRange(range)) == 10 { range.length += 1 }
            default: break
            }
            ranges.append(range)
            deleted += range.length
            cursor = NSMaxRange(range)
        }
        for range in ranges.reversed() { text.deleteCharacters(in: range) }
        return offsets
    }

    private mutating func add(_ kind: MarkdownFolds.Region.Kind, _ label: NSRange, _ end: Int) {
        let start = NSMaxRange(label)
        guard label.length > 0, start < end else { return }
        folds.append(.init(kind: kind, label: label, body: NSRange(location: start, length: end - start)))
    }

    mutating func record(_ events: [Event], offsets: [Int], at base: Int, in text: NSString) -> [NSRange] {
        guard offsets.count == events.count else { valid = false; return [] }
        var labels: [NSRange] = []
        var stack: [(level: Int, label: NSRange)] = []
        var items: [(start: Int, body: Int?, depth: Int, marker: NSRange?)] = []
        var pending = (level: 0, start: 0)
        func close(_ level: Int, at end: Int) {
            while stack.count > (items.last?.depth ?? 0), let h = stack.last, h.level >= level {
                stack.removeLast()
                add(.heading(level: h.level), h.label, end)
            }
        }
        for (event, offset) in zip(events, offsets) {
            let position = base + offset
            switch event {
            case let .heading(level):
                close(level, at: position)
                pending = (level, position)
            case .endHeading:
                let label = NSRange(location: pending.start, length: position - pending.start)
                labels.append(label)
                stack.append((pending.level, label))
            case .quoteStart, .item:
                items.append((position, nil, stack.count, nil))
            case let .compactItem(depth):
                let start = text.lineRange(for: NSRange(location: position, length: 0)).location
                var end = position
                for _ in 0..<depth where end < text.length {
                    end = NSMaxRange(text.lineRange(for: NSRange(location: end + 1, length: 0)))
                    if end > 0, [10, 0x2028].contains(text.character(at: end - 1)) { end -= 1 }
                }
                items.append((start, end, stack.count, NSRange(location: start, length: position - start)))
            case .body:
                items[items.count - 1].body = position
            case .quoteEnd, .endItem:
                close(0, at: position)
                let item = items.removeLast()
                if let body = item.body, body < position {
                    let label = item.marker ?? NSRange(location: item.start, length: body - item.start)
                    if item.marker != nil {
                        let range = NSRange(location: body, length: position - body)
                        if folds.last?.body != range {
                            folds.append(RenderedFold(kind: .listItem, label: label, body: range))
                        }
                        continue
                    }
                    if folds.last?.label != label || folds.last?.body.upperBound != position {
                        add(.listItem, label, position)
                    }
                }
            }
        }
        return labels
    }

    mutating func finish(_ blocks: [RenderedBlock], in text: NSString) -> [RenderedFold] {
        guard valid else { return [] }
        var stack: [(level: Int, label: NSRange)] = []
        func close(_ level: Int, at end: Int) {
            while let h = stack.last, h.level >= level {
                stack.removeLast()
                add(.heading(level: h.level), h.label, end)
            }
        }
        for block in blocks {
            if case let .heading(level, _, _, _) = block.kind {
                close(level, at: block.range.location)
                stack.append((level, block.range))
            }
        }
        close(0, at: text.length)
        // A quote may end with a newline shared with the next root block.
        // Wait for the complete string before deciding which separator to keep.
        return folds.compactMap { fold -> RenderedFold? in
            var start = fold.body.location
            let end = NSMaxRange(fold.body)
            if [10, 0x2028].contains(text.character(at: start)) {
                if end == start + 1 { return nil }
                if end < text.length, text.character(at: end) != 10 { start += 1 }
            }
            return RenderedFold(kind: fold.kind, label: fold.label, body: NSRange(location: start, length: end - start))
        }.sorted { $0.body.location == $1.body.location ? $0.body.length > $1.body.length : $0.body.location < $1.body.location }
    }
}
