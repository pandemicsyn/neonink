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
    package static let empty = Self(regions: [])

    @concurrent package static func parse(_ source: String, dialect: MarkdownDialect) async throws -> Self {
        try Task.checkCancellation()
        guard source.utf8.count <= DocumentSource.defaultMaxRenderBytes else { return Self(regions: []) }
        let projection = dialect.projection(of: source)
        return try await parse(projection.text, originalUTF8Offset: projection.originalUTF8Offset(forVisible:),
                               originalUTF16Range: projection.originalFoldRange)
    }

    /// Pass projected Markdown and the original coordinate maps when comments are hidden.
    @concurrent public static func parse(
        _ text: String,
        originalUTF8Offset: @Sendable (Int) -> Int = { $0 },
        originalUTF16Range: @Sendable (Range<Int>) -> Range<Int> = { $0 }
    ) async throws -> Self {
        try Task.checkCancellation()
        guard text.utf8.count <= DocumentSource.defaultMaxRenderBytes else { return Self(regions: []) }
        var parser = try FoldParser(text)
        try parser.collect(original: originalUTF8Offset)
        return try Self(regions: parser.regions(bytes: originalUTF8Offset, units: originalUTF16Range))
    }

    public func restored(_ saved: Set<MarkdownFoldID>) -> Set<MarkdownFoldID> {
        guard !saved.isEmpty else { return [] }
        return saved.intersection(regions.lazy.map(\.id))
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
        guard !closed.isEmpty else { return [] }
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

extension MarkdownProjection {
    /// At a join the default mapping skips the entire gap. The exclusive end
    /// instead needs the first original position at that visible boundary.
    func originalFoldRange(_ visible: Range<Int>) -> Range<Int> {
        let start = originalUTF16Offset(forVisible: visible.lowerBound)
        guard !visible.isEmpty else { return start..<start }
        var high = originalUTF16Offset(forVisible: visible.upperBound)
        if visibleUTF16Offset(forOriginal: high - 1) < visible.upperBound { return start..<high }
        var low = start
        while high - low > 1 {
            let mid = low + (high - low) / 2
            if visibleUTF16Offset(forOriginal: mid) < visible.upperBound { low = mid }
            else { high = mid }
        }
        return start..<high
    }
}

private struct FoldParser {
    struct Boundary {
        let byte: Int
        let unit: Int
        let identityStart: Int
        let trimmedEnd: Int
        let contentEnd: Int
    }

    struct Candidate {
        let kind: MarkdownFolds.Region.Kind
        let start: Int
        let body: Int
        let end: Int
        let path: Data
    }

    let source: [UInt8]
    let parserBytes: [UInt8]
    // Editor sessions normalize line endings and omit the BOM. Fingerprints
    // must survive that handoff while the parser and views use the real source.
    let identityBytes: [UInt8]
    let lines: [Boundary]
    var candidates: [Candidate] = []

    init(_ text: String) throws {
        let bytes = Array(text.utf8)
        source = bytes
        let header = MarkdownMetadata.frontmatterRange(in: text).map { text[$0].utf8.count }
        var i = header ?? (bytes.starts(with: [239, 187, 191]) ? 3 : 0)
        var units = String(decoding: bytes[..<i], as: UTF8.self).utf16.count
        let bom = bytes.starts(with: [239, 187, 191]) ? 3 : 0
        var removed = bom
        var normalized: [UInt8] = []
        let normalize = bom != 0 || text.utf8.contains(13)
        if normalize {
            normalized.reserveCapacity(bytes.count)
            for j in bom..<i {
                if bytes[j] == 13, j + 1 < i, bytes[j + 1] == 10 { removed += 1 }
                else { normalized.append(bytes[j] == 13 ? 10 : bytes[j]) }
            }
        }
        var trimmed = i - removed, content = i
        var starts = [Boundary(byte: i, unit: units, identityStart: i - removed, trimmedEnd: trimmed, contentEnd: i)]
        while i < bytes.count {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            let byte = bytes[i]
            if byte & 0xC0 != 0x80 { units += byte >= 0xF0 ? 2 : 1 }
            i += 1
            if byte != 32, byte != 9, byte != 10, byte != 13 {
                trimmed = i - removed
                if byte != 62 { content = i } // Empty quote prefixes are blank.
            }
            if byte == 13, i < bytes.count, bytes[i] == 10 { removed += 1; continue }
            if normalize { normalized.append(byte == 13 ? 10 : byte) }
            if byte == 10 || byte == 13 { starts.append(Boundary(byte: i, unit: units, identityStart: i - removed, trimmedEnd: trimmed, contentEnd: content)) }
        }
        if starts.last?.byte != i { starts.append(Boundary(byte: i, unit: units, identityStart: i - removed, trimmedEnd: trimmed, contentEnd: content)) }
        // Feed the same standalone-break boundaries as Read to cmark.
        // Each synthetic line has zero width in every source coordinate.
        var inserted = IndexSet()
        let offset = starts[0].byte
        if MarkdownPrefilter.hasBreak(text) {
            let body = String(decoding: bytes[offset...], as: UTF8.self)
            let separated = ReadingBreaks.separateBlocks(body) { inserted.insert($0) }
            if !inserted.isEmpty {
                starts = starts.enumerated().flatMap { index, boundary in
                    index > 0 && inserted.contains(index - 1) ? [boundary, boundary] : [boundary]
                }
                parserBytes = Array(bytes[..<offset]) + separated.utf8
            } else { parserBytes = bytes }
        } else { parserBytes = bytes }
        lines = starts
        identityBytes = normalize ? normalized : bytes
    }

    mutating func collect(original: (Int) -> Int) throws {
        guard lines.count > 1 else { return }
        try Task.checkCancellation()
        // Walk the native block tree directly. Converting even the inline descendants
        // to Swift Markup would recurse before our depth budget could take effect.
        cmark_gfm_core_extensions_ensure_registered()
        guard let parser = cmark_parser_new(0) else { return }
        defer { cmark_parser_free(parser) }
        for name in ["table", "tasklist"] {
            if let syntax = cmark_find_syntax_extension(name) {
                cmark_parser_attach_syntax_extension(parser, syntax)
            }
        }
        try parserBytes.withUnsafeBytes { buffer in
            let data = buffer.bindMemory(to: CChar.self)
            guard let base = data.baseAddress else { return }
            for offset in stride(from: lines[0].byte, to: data.count, by: 16384) {
                try Task.checkCancellation()
                cmark_parser_feed(parser, base + offset, min(16384, data.count - offset))
            }
        }
        guard let document = cmark_parser_finish(parser) else { return }
        defer { cmark_node_free(document) }
        try visit(document, end: lines.count - 1, path: Data(), depth: 0, original: original)
    }

    typealias Node = UnsafeMutablePointer<cmark_node>

    func blockEnd(_ node: Node) -> Int {
        let end = Int(cmark_node_get_end_line(node))
        // cmark finalizes Setext headings on the next input line. When another
        // block follows, that line belongs to the body, even if it is blank.
        if cmark_node_get_type(node) == CMARK_NODE_HEADING,
           end < lines.count, end > Int(cmark_node_get_start_line(node)) + 1 {
            // At EOF cmark may instead finish on the underline itself.
            if cmark_node_next(node) == nil, end == lines.count - 1 {
                let marker: UInt8 = cmark_node_get_heading_level(node) == 1 ? 61 : 45
                let last = source[lines[end - 1].byte..<lines[end].byte]
                if last.contains(marker), last.allSatisfy({ [marker, 32, 9, 10, 13, 62].contains($0) }) { return end }
            }
            return end - 1
        }
        return end
    }

    func headingStart(_ node: Node, start: Int, end: Int) throws -> Int {
        // cmark retains the paragraph start but removes reference definitions
        // from its normalized content. Count the remaining title lines backwards.
        guard end > start + 2, let text = cmark_node_get_string_content(node) else { return start }
        var count = 0, i = 0
        while text[i] != 0 {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            if text[i] == 10 { count += 1 }
            i += 1
        }
        if i > 0, text[i - 1] != 10 { count += 1 }
        return max(start, end - 1 - max(1, count))
    }

    func hasNestedList(after first: Node) throws -> Bool {
        var sibling = cmark_node_next(first)
        while let node = sibling {
            try Task.checkCancellation()
            if cmark_node_get_type(node) == CMARK_NODE_LIST { return true }
            sibling = cmark_node_next(node)
        }
        return false
    }

    /// Each block quote and list item owns a separate heading stack.
    mutating func visit(_ container: Node, end: Int, path: Data, depth: Int, original: (Int) -> Int) throws {
        guard depth < MarkdownParser.ResourceLimits.default.maximumNestingDepth else { return }
        var headings: [(level: Int, start: Int, body: Int, path: Data)] = []
        var next = cmark_node_first_child(container)
        while let child = next {
            next = cmark_node_next(child)
            try Task.checkCancellation()
            let type = cmark_node_get_type(child)
            let start = Int(cmark_node_get_start_line(child)) - 1
            let limit = min(end, blockEnd(child))
            guard start >= 0, start < limit else { continue }
            if type == CMARK_NODE_HEADING {
                let start = try headingStart(child, start: start, end: limit)
                // Read emits no block when projection removes the entire
                // title. Keep literal empty headings in unprojected Markdown.
                if cmark_node_first_child(child) == nil {
                    let a = lines[start].byte, b = lines[limit].byte
                    if b > a, original(b - 1) - original(a) > b - 1 - a { continue }
                }
                let level = Int(cmark_node_get_heading_level(child))
                while let last = headings.last, last.level >= level {
                    headings.removeLast()
                    add(.heading(level: last.level), last.start, last.body, start, last.path)
                }
                let key = try digest(headings.last?.path ?? path, start, limit)
                headings.append((level, start, limit, key))
            } else if type == CMARK_NODE_BLOCK_QUOTE || type == CMARK_NODE_LIST || type == CMARK_NODE_ITEM {
                var parent = headings.last?.path ?? path
                if type == CMARK_NODE_ITEM, let first = cmark_node_first_child(child) {
                    // A compact "- - child" has no separate parent paragraph.
                    // Keep its marker line and collapse subsequent lines only.
                    let compact = cmark_node_get_type(first) == CMARK_NODE_LIST
                    let body = compact ? start + 1 : blockEnd(first)
                    if start < body, body < limit, try compact || hasNestedList(after: first) {
                        parent = try digest(parent, start, body)
                        add(.listItem, start, body, limit, parent)
                    }
                }
                try visit(child, end: limit, path: parent, depth: depth + 1, original: original)
            }
        }
        for heading in headings {
            add(.heading(level: heading.level), heading.start, heading.body, end, heading.path)
        }
    }

    func feed(_ hash: inout SHA256, _ range: Range<Int>) throws {
        for i in stride(from: range.lowerBound, to: range.upperBound, by: 16384) {
            try Task.checkCancellation()
            hash.update(data: identityBytes[i..<min(i + 16384, range.upperBound)])
        }
    }

    func digest(_ path: Data, _ start: Int, _ end: Int) throws -> Data {
        var hash = SHA256()
        hash.update(data: path)
        let lower = lines[start].identityStart
        try feed(&hash, lower..<max(lower, lines[end].trimmedEnd))
        return Data(hash.finalize())
    }

    mutating func add(_ kind: MarkdownFolds.Region.Kind, _ start: Int, _ body: Int, _ end: Int, _ path: Data) {
        guard body < end, lines[end].contentEnd > lines[body].byte else { return }
        candidates.append(Candidate(kind: kind, start: start, body: body, end: end, path: path))
    }

    /// Fold bodies form a tree. Consume each raw segment once and substitute the
    /// child digest in its parent. Length prefixes keep the segments unambiguous.
    func fingerprints(_ ordered: [Candidate]) throws -> [Data] {
        var keys = Array(repeating: Data(), count: ordered.count)
        var next = 0
        func consume() throws -> Data {
            try Task.checkCancellation()
            let index = next
            next += 1
            let item = ordered[index]
            var cursor = lines[item.body].identityStart
            let upper = lines[item.end].trimmedEnd
            var hash = SHA256()
            func append(through end: Int) throws {
                let length = max(0, end - cursor)
                withUnsafeBytes(of: UInt64(length).bigEndian) { hash.update(bufferPointer: $0) }
                try feed(&hash, cursor..<(cursor + length))
            }
            while next < ordered.count, ordered[next].body < item.end {
                let child = ordered[next]
                try append(through: lines[child.body].identityStart)
                hash.update(data: try consume())
                cursor = lines[child.end].trimmedEnd
            }
            try append(through: upper)
            let body = Data(hash.finalize())
            var prefix = item.path
            prefix.append(item.kind == .listItem ? 0 : 1)
            prefix.append(body)
            keys[index] = Data(SHA256.hash(data: prefix))
            return body
        }
        while next < ordered.count { _ = try consume() }
        return keys
    }

    func regions(bytes: (Int) -> Int, units: (Range<Int>) -> Range<Int>) throws -> [MarkdownFolds.Region] {
        func span(_ start: Int, _ end: Int) -> MarkdownFolds.Span {
            .init(
                utf8: MarkdownFolds.original(lines[start].byte..<lines[end].byte, map: bytes),
                utf16: units(lines[start].unit..<lines[end].unit)
            )
        }
        var ordered: [Candidate] = []
        let sorted = try candidates.sorted {
            try Task.checkCancellation()
            return $0.body == $1.body ? $0.end > $1.end : $0.body < $1.body
        }
        for candidate in sorted {
            try Task.checkCancellation()
            if let last = ordered.last, last.start == candidate.start, last.body == candidate.body, last.end == candidate.end {
                // A heading on the list marker line owns the single control.
                if candidate.kind != .listItem { ordered[ordered.count - 1] = candidate }
            } else {
                ordered.append(candidate)
            }
        }
        let keys = try fingerprints(ordered)
        var seen = Set<Data>(), repeated = Set<Data>()
        for key in keys {
            try Task.checkCancellation()
            if !seen.insert(key).inserted { repeated.insert(key) }
        }
        // Identical sections can be distinguished only within an unchanged revision.
        var revision = Data()
        if !repeated.isEmpty {
            var hash = SHA256()
            try feed(&hash, identityBytes.indices)
            revision = Data(hash.finalize())
        }
        return try zip(ordered, keys).map { candidate, fingerprint in
            try Task.checkCancellation()
            var key = fingerprint
            if repeated.contains(key) {
                key.append(revision)
                key.append(contentsOf: String(candidate.start).utf8)
                key = Data(SHA256.hash(data: key))
            }
            return .init(id: MarkdownFoldID(key), kind: candidate.kind, label: span(candidate.start, candidate.body), body: span(candidate.body, candidate.end))
        }
    }
}
