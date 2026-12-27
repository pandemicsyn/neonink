import Foundation
import NeonInkCore

/// All coordinates are UTF-16. A displayed join has two full positions:
/// range starts favor the following text and ends favor the preceding text.
package struct ReaderProjection: Sendable {
    package struct Control: Sendable {
        package let id: MarkdownFoldID
        package let fold: RenderedFold
    }

    package let controls: [Control]
    private let joins: [(full: NSRange, displayed: Int)]

    package init(_ document: RenderedMarkdownDocument, model: MarkdownFolds?, closed: Set<MarkdownFoldID>) {
        guard let model, model.regions.count == document.foldRanges.count,
              zip(model.regions, document.foldRanges).allSatisfy({ $0.kind == $1.kind }) else {
            controls = []
            joins = []
            return
        }
        controls = zip(model.regions, document.foldRanges).map { Control(id: $0.id, fold: $1) }
        var ranges: [NSRange] = []
        for control in controls where closed.contains(control.id) {
            let body = control.fold.body
            if let last = ranges.last, NSMaxRange(last) >= body.location {
                ranges[ranges.count - 1] = NSUnionRange(last, body)
            } else { ranges.append(body) }
        }
        var removed = 0
        joins = ranges.map { range in
            defer { removed += range.length }
            return (range, range.location - removed)
        }
    }

    private func previous(_ includes: (NSRange, Int) -> Bool) -> (full: NSRange, displayed: Int)? {
        var low = 0, high = joins.count
        while low < high {
            let mid = (low + high) / 2
            if includes(joins[mid].full, joins[mid].displayed) { low = mid + 1 }
            else { high = mid }
        }
        return low > 0 ? joins[low - 1] : nil
    }

    package func displayed(_ offset: Int) -> Int {
        guard let join = previous({ range, _ in range.location <= offset }) else { return offset }
        return join.displayed + max(0, offset - NSMaxRange(join.full))
    }

    package func displayed(_ range: NSRange) -> NSRange {
        let start = displayed(range.location)
        return NSRange(location: start, length: displayed(NSMaxRange(range)) - start)
    }

    package func full(_ offset: Int) -> Int {
        guard let join = previous({ _, position in position <= offset }) else { return offset }
        return NSMaxRange(join.full) + (offset - join.displayed)
    }

    /// Passage actions require one contiguous, entirely visible selection.
    package func selection(_ range: NSRange) -> NSRange? {
        let start = full(range.location)
        guard range.length == 0 || full(NSMaxRange(range) - 1) - start == range.length - 1 else { return nil }
        return NSRange(location: start, length: range.length)
    }

    package func display(_ full: RenderedMarkdownDocument) -> RenderedMarkdownDocument {
        guard !joins.isEmpty else { return full }
        let text = NSMutableAttributedString(attributedString: full.attributedString)
        for join in joins.reversed() { text.deleteCharacters(in: join.full) }
        func visible(_ range: NSRange) -> NSRange? {
            let mapped = displayed(range)
            return mapped.length == 0 ? nil : mapped
        }
        return RenderedMarkdownDocument(
            attributedString: NSAttributedString(attributedString: text),
            blocks: full.blocks.compactMap { block in
                guard let range = visible(block.range) else { return nil }
                return RenderedBlock(index: block.index, range: range, kind: block.kind, plainTextSnippet: block.plainTextSnippet)
            },
            headings: full.headings.compactMap { heading in
                visible(heading.range).map { RenderedHeading(outline: heading.outline, range: $0) }
            },
            codeBlockRanges: full.codeBlockRanges.compactMap(visible),
            blockquoteRanges: full.blockquoteRanges.compactMap(visible),
            mermaidDiagrams: full.mermaidDiagrams.compactMap { diagram in
                guard let range = visible(diagram.range) else { return nil }
                return RenderedMermaidDiagram(id: diagram.id, index: diagram.index, range: range,
                                              sourceRange: displayed(diagram.sourceRange), attachmentRange: displayed(diagram.attachmentRange),
                                              source: diagram.source, estimatedHeight: diagram.estimatedHeight)
            },
            hasEmbeddedFiles: full.hasEmbeddedFiles
        )
    }
}
