import Foundation
import Yams

package struct TagRename: Sendable {
    package let old: String
    package let new: String
    private let destinationBranch: String?

    package init?(from: String, to: String) {
        // An implicit parent like 2026 in #2026/travel can be numeric.
        let source = from.hasPrefix("#") ? String(from.dropFirst()) : from
        guard MarkdownMetadata.validTag(from) != nil || MarkdownMetadata.validTag(from + "/a") != nil,
              let new = MarkdownMetadata.validTag(to) else { return nil }
        old = MarkdownMetadata.key(source)
        self.new = new
        let target = MarkdownMetadata.key(new)
        destinationBranch = target.hasPrefix(old + "/") ? target : nil
    }

    func replacement(_ tag: String) -> String? {
        // Merging into a child keeps the destination subtree intact. Repeating
        // the operation must never insert another copy of the child path.
        if let destinationBranch {
            let key = MarkdownMetadata.key(tag)
            if key == destinationBranch || key.hasPrefix(destinationBranch + "/") { return nil }
        }
        let parts = tag.split(separator: "/")
        let depth = old.split(separator: "/").count
        guard MarkdownMetadata.key(parts.prefix(depth).joined(separator: "/")) == old else { return nil }
        let result = ([new] + parts.dropFirst(depth).map(String.init)).joined(separator: "/")
        return result.utf8.elementsEqual(tag.utf8) ? nil : result
    }

    struct Change {
        let data: Data
        let count: Int
        let before: String
        let after: String
        let hidden: Hidden
    }

    /// Changes inside vault comments, which Read leaves out.
    package struct Hidden: Sendable, Equatable {
        package struct Passage: Sendable, Equatable {
            package let before: String
            package let after: String
        }

        package var count = 0
        /// One passage can cover several nearby changes.
        package var passages = [Passage]()
        package var truncated = false
        static let limit = 20
    }

    enum Unsafe: Error { case syntax }
    private struct Edit {
        let range: Range<Int>
        let text: String
    }

    private static func applying(_ edits: [Edit], to source: String) throws -> Data {
        let bytes = Data(source.utf8)
        var result = Data()
        var cursor = 0
        for edit in edits {
            guard cursor <= edit.range.lowerBound, edit.range.upperBound <= bytes.count else { throw Unsafe.syntax }
            result.append(bytes[cursor..<edit.range.lowerBound])
            result.append(contentsOf: edit.text.utf8)
            cursor = edit.range.upperBound
        }
        result.append(bytes[cursor...])
        return result
    }

    func rewrite(_ source: String, metadata: MarkdownMetadata, hidesComments: Bool = false) throws -> Change? {
        let header = MarkdownMetadata.frontmatter(source)
        let first = source.prefix { !$0.isNewline }
        if header == nil, first.drop(while: { $0 == "\u{FEFF}" }).trimmingCharacters(in: .whitespaces) == "---" {
            // A thematic break can open a note too. Look for a properties
            // key even in unfinished headers, and for the name inside a
            // delimited but unparseable header (including oversized ones).
            let rest = source.dropFirst(first.count).dropFirst()
            let candidate = rest.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            let end = candidate.firstIndex { line in
                ["---", "..."].contains(line.trimmingCharacters(in: .whitespaces))
            }
            let payload = candidate[..<(end ?? candidate.endIndex)].joined(separator: "\n")
            if payload.range(of: #"(?i)\btags\b["']?\s*:"#, options: .regularExpression) != nil
                || (end != nil && MarkdownMetadata.key(payload).contains(old)) {
                throw Unsafe.syntax
            }
        }
        guard metadata.tagPaths.contains(old) else { return nil }
        let start = header?.range.upperBound ?? source.startIndex
        let body = String(source[start...])
        let offset = source.utf8.distance(from: source.startIndex, to: start)
        var edits = try header.map { try yamlEdits(String(source[$0.range]), mapping: $0.mapping) } ?? []
        let inline = try inlineEdits(body, offset: offset)
        edits += inline.edits
        guard !edits.isEmpty else { return nil }
        let data = try Self.applying(edits, to: source)
        let updated = String(decoding: data, as: UTF8.self)
        let parsed = MarkdownMetadata.parse(updated)
        let expected = metadata.tags.map { MarkdownMetadata.key(replacement($0) ?? $0) }
        guard data.count <= DocumentWriteLimits.default.maxInputBytes,
              Set(parsed.metadata.tags.map(MarkdownMetadata.key)) == Set(expected),
              parsed.metadata.aliases == metadata.aliases,
              (header == nil) == (MarkdownMetadata.frontmatterRange(in: updated) == nil),
              Self.occurrences(parsed.body).map({ Data($0.utf8) }) == inline.expected else { throw Unsafe.syntax }
        let hiddenEdits = hidesComments ? Self.hiddenEdits(edits, in: source) : []
        // Hidden changes have their own passages, so lead with a visible one.
        let lead = edits.indices.first { !hiddenEdits.contains($0) } ?? 0
        let excerpts = Excerpts(edits: edits, source: source, updated: updated)
        let visible = excerpts.passage(around: lead, before: 70, after: 300).passage
        return Change(data: data, count: edits.count, before: visible.before, after: visible.after, hidden: Self.hidden(edits, at: hiddenEdits, in: excerpts))
    }

    private static func hiddenEdits(_ edits: [Edit], in source: String) -> IndexSet {
        let projection = MarkdownDialect(hidesComments: true).projection(of: source)
        return IndexSet(edits.indices.filter { projection.hides(utf8: edits[$0].range) })
    }

    private static func hidden(_ edits: [Edit], at hidden: IndexSet, in excerpts: Excerpts) -> Hidden {
        var result = Hidden()
        result.count = hidden.count
        var shown = 0
        for index in hidden where edits[index].range.upperBound > shown {
            guard result.passages.count < Hidden.limit else {
                result.truncated = true
                break
            }
            let next = excerpts.passage(around: index, before: 60, after: 120)
            shown = next.end
            result.passages.append(next.passage)
        }
        return result
    }

    /// Cuts both passages at the same places in the note, so every change in
    /// `before` also appears in `after`, however long the new name is.
    private struct Excerpts {
        let edits: [Edit]
        let source: String
        let updated: String
        private let bytes: [UInt8]

        init(edits: [Edit], source: String, updated: String) {
            self.edits = edits
            self.source = source
            self.updated = updated
            bytes = Array(source.utf8)
        }

        /// The edit with its number sign. Property edits can touch each other,
        /// so only step back over `#`.
        private func tag(_ edit: Edit) -> Range<Int> {
            let start = edit.range.lowerBound
            let marked = start > 0 && bytes[start - 1] == UInt8(ascii: "#")
            return (marked ? start - 1 : start)..<edit.range.upperBound
        }

        private func moved(_ offset: Int) -> Int {
            edits.reduce(offset) { $1.range.upperBound <= offset ? $0 + $1.text.utf8.count - $1.range.count : $0 }
        }

        func passage(around index: Int, before: Int, after: Int) -> (passage: Hidden.Passage, end: Int) {
            func position(_ offset: Int) -> String.Index { source.utf8.index(source.startIndex, offsetBy: offset) }
            func offset(_ position: String.Index) -> Int { source.utf8.distance(from: source.startIndex, to: position) }
            let edit = edits[index].range
            let start = source.index(position(edit.lowerBound), offsetBy: -before, limitedBy: source.startIndex) ?? source.startIndex
            let end = source.index(position(edit.upperBound), offsetBy: after, limitedBy: source.endIndex) ?? source.endIndex
            var range = offset(start)..<offset(end)
            // Take in a tag cut by either end. Trimming must leave these tags whole.
            var changed = tag(edits[index])
            for other in edits.map(tag) where other.overlaps(range) {
                changed = min(changed.lowerBound, other.lowerBound)..<max(changed.upperBound, other.upperBound)
                range = min(range.lowerBound, other.lowerBound)..<max(range.upperBound, other.upperBound)
            }
            var lower = position(range.lowerBound), upper = position(range.upperBound)
            let first = position(changed.lowerBound), last = position(changed.upperBound)
            // Drop a word cut by either end. Long links and languages written
            // without spaces have no near break, so keep their text.
            let reach = 24
            if lower > source.startIndex {
                if !source[source.index(before: lower)].isWhitespace, let space = source[lower..<first].prefix(reach).firstIndex(where: \.isWhitespace) { lower = space }
                lower = source[lower..<first].firstIndex { !$0.isWhitespace } ?? first
            }
            if upper < source.endIndex {
                if !source[upper].isWhitespace, let space = source[last..<upper].suffix(reach).lastIndex(where: \.isWhitespace) { upper = space }
                while upper > last, source[source.index(before: upper)].isWhitespace { upper = source.index(before: upper) }
            }
            let opening = source[..<lower].contains { !$0.isWhitespace } ? "…" : ""
            let closing = source[upper...].contains { !$0.isWhitespace } ? "…" : ""
            let cut = moved(offset(lower))..<moved(offset(upper))
            let begin = updated.utf8.index(updated.startIndex, offsetBy: cut.lowerBound)
            let finish = updated.utf8.index(begin, offsetBy: cut.count)
            return (.init(before: opening + source[lower..<upper] + closing, after: opening + updated[begin..<finish] + closing), offset(upper))
        }
    }

    private static func occurrences(_ body: String) -> [String] {
        var tags = [String]()
        MarkdownMetadata.inlineTags(in: body) { tags.append($0) }
        return tags
    }

    // Mark literal candidates in a disposable parse. Only prose occurrences that
    // round-trip in the same order can authorize a source edit, even on lines
    // containing identical spellings in code, links and shifted table cells.
    private static let raw = try! NSRegularExpression(pattern: #"#([\p{L}\p{M}\p{N}_/-]+)"#)
    private func inlineEdits(_ body: String, offset: Int) throws -> (edits: [Edit], expected: [Data]) {
        let originals = Self.occurrences(body)
        var probes = [Edit]()
        var locations = [String: Range<Int>]()
        let prefix = "ni" + UUID().uuidString
        for match in Self.raw.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            guard let range = Range(match.range(at: 1), in: body) else { continue }
            let tag = String(body[range])
            guard MarkdownMetadata.validTag(tag) != nil, replacement(tag) != nil else { continue }
            let start = body.utf8.distance(from: body.startIndex, to: range.lowerBound)
            guard probes.count < 32768 else { throw Unsafe.syntax }
            let marker = prefix + "x\(probes.count)"
            locations[marker] = (offset + start)..<(offset + start + tag.utf8.count)
            probes.append(Edit(range: start..<(start + tag.utf8.count), text: marker))
        }
        let marked = try Self.occurrences(String(decoding: Self.applying(probes, to: body), as: UTF8.self))
        guard marked.count == originals.count else { throw Unsafe.syntax }
        var edits = [Edit]()
        var expected = [Data]()
        for (tag, marker) in zip(originals, marked) {
            if MarkdownMetadata.validTag(tag) != nil, let next = replacement(tag) {
                guard let range = locations[marker], MarkdownMetadata.validTag(next) != nil,
                      body.utf8.dropFirst(range.lowerBound - offset).prefix(range.count).elementsEqual(tag.utf8) else { throw Unsafe.syntax }
                edits.append(Edit(range: range, text: next))
                expected.append(Data(next.utf8))
            } else {
                guard marker.utf8.elementsEqual(tag.utf8) else { throw Unsafe.syntax }
                expected.append(Data(tag.utf8))
            }
        }
        return (edits, expected)
    }
}

private extension TagRename {
    private func yamlEdits(_ source: String, mapping: Node.Mapping) throws -> [Edit] {
        // libYAML also counts these as line breaks. Never map its marks
        // through a different set of lines, even if the wrong token matches.
        guard !source.unicodeScalars.contains(where: { [0x85, 0x2028, 0x2029].contains($0.value) }) else { throw Unsafe.syntax }
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
        let bytes = Data(source.utf8)
        var edits = [Edit]()
        for (property, value) in mapping where property.scalar?.string.lowercased() == "tags" {
            let nodes = value.sequence.map(Array.init) ?? [value]
            func name(_ node: Node) -> String? {
                guard let scalar = node.scalar, scalar.string.utf8.count <= 1024 else { return nil }
                let text = scalar.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if scalar.style == .plain, text.lowercased() == "null" { return nil }
                return MarkdownMetadata.validTag(text)
            }
            // Yams can report .any for a parsed sequence. Trust the opening
            // punctuation at its mark, and remove only a clean list item.
            var opener: UInt8?
            if let mark = value.sequence?.mark, lines.indices.contains(mark.line), mark.column > 0 {
                let line = lines[mark.line]
                opener = line.unicodeScalars.dropFirst(mark.column - 1).first.flatMap { UInt8(exactly: $0.value) }
            }
            let retained = Set(nodes.compactMap(name).filter { replacement($0) == nil }.map(MarkdownMetadata.key))
            for node in nodes {
                guard let tag = name(node), let next = replacement(tag), let scalar = node.scalar else { continue }
                guard MarkdownMetadata.validTag(next) != nil, let mark = scalar.mark,
                      lines.indices.contains(mark.line), mark.column > 0 else { throw Unsafe.syntax }
                // Yams uses one-based scalar columns. Line zero is the opening delimiter.
                let line = lines[mark.line]
                guard let index = line.unicodeScalars.index(line.startIndex, offsetBy: mark.column - 1, limitedBy: line.endIndex) else { throw Unsafe.syntax }
                let quote: String
                switch scalar.style {
                case .singleQuoted: quote = "'"
                case .doubleQuoted: quote = "\""
                case .plain:
                    guard next.lowercased() != "null" else { throw Unsafe.syntax }
                    quote = ""
                default: throw Unsafe.syntax
                }
                let token = quote + scalar.string + quote
                let start = source.utf8.distance(from: source.startIndex, to: index)
                let end = start + token.utf8.count
                guard line.utf8[index...].starts(with: token.utf8),
                      let position = token.range(of: tag, options: .literal) else { throw Unsafe.syntax }
                let lower = start + token.utf8.distance(from: token.startIndex, to: position.lowerBound)
                let range = lower..<(lower + tag.utf8.count)
                guard bytes[range].elementsEqual(tag.utf8) else { throw Unsafe.syntax }
                if MarkdownMetadata.key(next) != MarkdownMetadata.key(tag), retained.contains(MarkdownMetadata.key(next)) {
                    let lineStart = source.utf8.distance(from: source.startIndex, to: line.startIndex)
                    let lineEnd = lineStart + line.utf8.count
                    if opener == UInt8(ascii: "-"),
                       String(decoding: bytes[lineStart..<start], as: UTF8.self).trimmingCharacters(in: .whitespaces) == "-",
                       bytes[end..<lineEnd].allSatisfy({ $0 == 32 || $0 == 9 }), lines.indices.contains(mark.line + 1) {
                        let limit = source.utf8.distance(from: source.startIndex, to: lines[mark.line + 1].startIndex)
                        edits.append(Edit(range: lineStart..<limit, text: ""))
                        continue
                    }
                    if opener == UInt8(ascii: "[") {
                        let space: (UInt8) -> Bool = { $0 == 32 || $0 == 9 }
                        let tail = bytes[end..<lineEnd].drop(while: space)
                        if tail.first == 44, let following = tail.dropFirst().drop(while: space).first, following != 35 {
                            edits.append(Edit(range: start..<tail.dropFirst().drop(while: space).startIndex, text: ""))
                            continue
                        }
                        if tail.first == 93, let comma = bytes[lineStart..<start].lastIndex(where: { !space($0) }),
                           bytes[comma] == 44, comma >= (edits.last?.range.upperBound ?? 0) {
                            edits.append(Edit(range: comma..<end, text: ""))
                            continue
                        }
                    }
                }
                edits.append(Edit(range: range, text: next))
            }
        }
        return edits
    }
}
