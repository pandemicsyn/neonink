import cmark_gfm
import cmark_gfm_extensions
import CryptoKit
import Foundation
import MarkdownKit

public struct MarkdownFolds: Sendable {
    public struct Region: Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case heading(level: Int)
            case listItem
        }

        public let id: MarkdownFoldID
        public let kind: Kind
        public let label: Span
        public let body: Span
    }

    public struct Span: Sendable, Equatable {
        public let utf8: Range<Int>
        public let utf16: Range<Int>
    }

    /// Source order, outermost first. All coordinates refer to the original Markdown.
    public let regions: [Region]

    /// Pass projected Markdown and both original-offset functions when comments are hidden.
    @concurrent public static func parse(
        _ text: String,
        originalUTF8Offset: @Sendable (Int) -> Int = { $0 },
        originalUTF16Offset: @Sendable (Int) -> Int = { $0 }
    ) async throws -> Self {
        try Task.checkCancellation()
        guard text.utf8.count <= DocumentSource.defaultMaxRenderBytes else { return Self(regions: []) }
        var parser = try FoldParser(text)
        try parser.collect()
        return try Self(regions: parser.regions(bytes: originalUTF8Offset, units: originalUTF16Offset))
    }

    public func restored(_ saved: Set<MarkdownFoldID>) -> Set<MarkdownFoldID> {
        saved.intersection(regions.lazy.map(\.id))
    }

    /// Enclosure and reveal queries use original UTF-8 offsets.
    public func enclosing(_ offset: Int) -> [Region] {
        regions.filter { $0.body.utf8.contains(offset) }
    }

    public func enclosing(_ target: Range<Int>) -> [Region] {
        if target.isEmpty { return enclosing(target.lowerBound) }
        return regions.filter { $0.body.utf8.lowerBound <= target.lowerBound && target.upperBound <= $0.body.utf8.upperBound }
    }

    /// A match can start outside a fold and extend into it.
    public func toReveal(_ target: Range<Int>, closed: Set<MarkdownFoldID>) -> Set<MarkdownFoldID> {
        Set(regions.compactMap {
            let body = $0.body.utf8
            return closed.contains($0.id) && (target.isEmpty ? body.contains(target.lowerBound) : body.overlaps(target)) ? $0.id : nil
        })
    }

    public func hidden(closed: Set<MarkdownFoldID>) -> [Span] {
        var spans: [Span] = []
        for region in regions where closed.contains(region.id) {
            let next = region.body
            if let last = spans.last, last.utf8.upperBound >= next.utf8.lowerBound {
                spans[spans.count - 1] = Span(
                    utf8: last.utf8.lowerBound..<max(last.utf8.upperBound, next.utf8.upperBound),
                    utf16: last.utf16.lowerBound..<max(last.utf16.upperBound, next.utf16.upperBound)
                )
            } else {
                spans.append(next)
            }
        }
        return spans
    }

    static func original(_ range: Range<Int>, map: (Int) -> Int) -> Range<Int> {
        let start = map(range.lowerBound)
        // Mapping the exclusive end would absorb a removed comment at the boundary.
        return start..<(range.isEmpty ? start : map(range.upperBound - 1) + 1)
    }
}

private struct FoldParser {
    struct Boundary {
        let byte: Int
        let unit: Int
    }

    struct Candidate {
        let kind: MarkdownFolds.Region.Kind
        let start: Int
        let body: Int
        let end: Int
        let key: Data
    }

    let source: [UInt8]
    let lines: [Boundary]
    var candidates: [Candidate] = []
    var seen = Set<Data>()
    var repeated = Set<Data>()

    init(_ text: String) throws {
        let bytes = Array(text.utf8)
        source = bytes
        let header = MarkdownMetadata.frontmatterRange(in: text).map { text[$0].utf8.count }
        var i = header ?? (bytes.starts(with: [239, 187, 191]) ? 3 : 0)
        var units = String(decoding: bytes[..<i], as: UTF8.self).utf16.count
        var starts = [Boundary(byte: i, unit: units)]
        while i < bytes.count {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            let byte = bytes[i]
            if byte & 0xC0 != 0x80 { units += byte >= 0xF0 ? 2 : 1 }
            i += 1
            if byte == 13, i < bytes.count, bytes[i] == 10 { continue }
            if byte == 10 || byte == 13 { starts.append(Boundary(byte: i, unit: units)) }
        }
        if starts.last?.byte != i { starts.append(Boundary(byte: i, unit: units)) }
        lines = starts
    }

    mutating func collect() throws {
        guard lines.count > 1 else { return }
        try Task.checkCancellation()
        // Walk the native block tree directly. Converting even the inline descendants
        // to Swift Markup would recurse before our depth budget could take effect.
        cmark_gfm_core_extensions_ensure_registered()
        guard let parser = cmark_parser_new(0) else { return }
        defer { cmark_parser_free(parser) }
        for name in ["table", "tasklist", "strikethrough"] {
            cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension(name))
        }
        try source.withUnsafeBytes { buffer in
            let data = buffer.bindMemory(to: CChar.self)
            guard let base = data.baseAddress else { return }
            for offset in stride(from: lines[0].byte, to: data.count, by: 16384) {
                try Task.checkCancellation()
                cmark_parser_feed(parser, base + offset, min(16384, data.count - offset))
            }
        }
        guard let document = cmark_parser_finish(parser) else { return }
        defer { cmark_node_free(document) }
        try visit(document, end: lines.count - 1, path: Data(), depth: 0)
    }

    typealias Node = UnsafeMutablePointer<cmark_node>

    func blockEnd(_ node: Node) -> Int {
        let end = Int(cmark_node_get_end_line(node))
        // cmark finalizes Setext headings on the next input line. When another
        // block follows, that line belongs to the body, even if it is blank.
        if cmark_node_get_type(node) == CMARK_NODE_HEADING,
           end > Int(cmark_node_get_start_line(node)) + 1, cmark_node_next(node) != nil {
            return end - 1
        }
        return end
    }

    func hasNestedList(after first: Node) -> Bool {
        var sibling = cmark_node_next(first)
        while let node = sibling {
            if cmark_node_get_type(node) == CMARK_NODE_LIST { return true }
            sibling = cmark_node_next(node)
        }
        return false
    }

    /// Each block quote and list item owns a separate heading stack.
    mutating func visit(_ container: Node, end: Int, path: Data, depth: Int) throws {
        guard depth < MarkdownParser.ResourceLimits.default.maximumNestingDepth else { return }
        var headings: [(level: Int, start: Int, body: Int, path: Data, index: Int)] = []
        var index = 0
        var next = cmark_node_first_child(container)
        while let child = next {
            next = cmark_node_next(child)
            try Task.checkCancellation()
            index += 1
            let type = cmark_node_get_type(child)
            let start = Int(cmark_node_get_start_line(child)) - 1
            let limit = min(end, blockEnd(child))
            guard start >= 0, start < limit else { continue }
            if type == CMARK_NODE_HEADING {
                let level = Int(cmark_node_get_heading_level(child))
                while let last = headings.last, last.level >= level {
                    headings.removeLast()
                    if last.index + 1 < index {
                        add(.heading(level: last.level), last.start, last.body, start, last.path)
                    }
                }
                let key = digest(headings.last?.path ?? path, start, limit)
                headings.append((level, start, limit, key, index))
            } else if type == CMARK_NODE_BLOCK_QUOTE || type == CMARK_NODE_LIST || type == CMARK_NODE_ITEM {
                var parent = headings.last?.path ?? path
                if type == CMARK_NODE_ITEM, let first = cmark_node_first_child(child) {
                    // A compact "- - child" has no separate parent paragraph.
                    // Keep its marker line and collapse subsequent lines only.
                    let compact = cmark_node_get_type(first) == CMARK_NODE_LIST
                    let body = compact ? start + 1 : blockEnd(first)
                    if start < body, body < limit, compact || hasNestedList(after: first) {
                        parent = digest(parent, start, body)
                        add(.listItem, start, body, limit, parent)
                    }
                }
                try visit(child, end: limit, path: parent, depth: depth + 1)
            }
        }
        for heading in headings where heading.index < index {
            add(.heading(level: heading.level), heading.start, heading.body, end, heading.path)
        }
    }

    func digest(_ path: Data, _ start: Int, _ end: Int) -> Data {
        var hash = SHA256()
        hash.update(data: path)
        let lower = lines[start].byte
        var upper = lines[end].byte
        while upper > lower, [9, 10, 13, 32].contains(source[upper - 1]) { upper -= 1 }
        hash.update(data: source[lower..<upper])
        return Data(hash.finalize())
    }

    mutating func add(_ kind: MarkdownFolds.Region.Kind, _ start: Int, _ body: Int, _ end: Int, _ path: Data) {
        guard body < end else { return }
        var prefix = path
        prefix.append(kind == .listItem ? 0 : 1)
        let key = digest(prefix, body, end)
        if !seen.insert(key).inserted { repeated.insert(key) }
        candidates.append(Candidate(kind: kind, start: start, body: body, end: end, key: key))
    }

    func regions(bytes: (Int) -> Int, units: (Int) -> Int) throws -> [MarkdownFolds.Region] {
        func span(_ start: Int, _ end: Int) -> MarkdownFolds.Span {
            .init(
                utf8: MarkdownFolds.original(lines[start].byte..<lines[end].byte, map: bytes),
                utf16: MarkdownFolds.original(lines[start].unit..<lines[end].unit, map: units)
            )
        }
        // Identical sections can be distinguished only within an unchanged revision.
        let revision = repeated.isEmpty ? Data() : Data(SHA256.hash(data: source))
        return try candidates.sorted { $0.body == $1.body ? $0.end > $1.end : $0.body < $1.body }.map { candidate in
            try Task.checkCancellation()
            var key = candidate.key
            if repeated.contains(key) {
                key.append(revision)
                key.append(contentsOf: String(candidate.start).utf8)
                key = Data(SHA256.hash(data: key))
            }
            return .init(id: MarkdownFoldID(key), kind: candidate.kind, label: span(candidate.start, candidate.body), body: span(candidate.body, candidate.end))
        }
    }
}
