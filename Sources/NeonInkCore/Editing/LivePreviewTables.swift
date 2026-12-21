import AppKit

/// Find small, standalone pipe tables only where TextKit requests paragraphs.
/// No table index or document-wide parse is needed when opening a note.
@MainActor
final class LivePreviewTables {
    static let maxLines = 98 // Header, delimiter and up to 96 body rows.
    static let maxLength = 16 * 1024

    private struct Region {
        var range: NSRange
        let table: NSRange?
        let oversized: Bool
        var didParse = false
        var preview: LivePreviewTable?
    }

    private let theme: ResolvedThemeSnapshot
    private let previews = NSCache<NSData, LivePreviewTable>()
    private var recent: Region?
    private(set) var editing: NSRange?
    private(set) var parseCount = 0

    init(theme: ResolvedThemeSnapshot) {
        self.theme = theme
        previews.countLimit = 16
        previews.totalCostLimit = 64 * 1024 * 1024
    }

    func reset() {
        recent = nil
        editing = nil
    }

    private func isPipeLine(_ line: NSRange, in text: NSString) -> Bool {
        line.length > 0
            && text.range(of: "|", options: .literal, range: line).location != NSNotFound
    }

    /// Cache the surrounding run, including misses. In particular, a large
    /// pipe-delimited log must not trigger a scan back to its start for every row.
    private func region(at line: NSRange, in text: NSString) -> Region? {
        if let recent, NSLocationInRange(line.location, recent.range) { return recent }
        guard isPipeLine(line, in: text) else { return nil }
        if let recent, recent.oversized, line.location == NSMaxRange(recent.range) {
            self.recent?.range.length += line.length
            return self.recent
        }
        var lines = [line]
        var start = line.location
        var end = NSMaxRange(line)
        while start > 0, lines.count <= Self.maxLines, end - start <= Self.maxLength {
            let previous = text.paragraphRange(for: NSRange(location: start - 1, length: 0))
            guard isPipeLine(previous, in: text) else { break }
            lines.append(previous)
            start = previous.location
        }
        lines.reverse()
        while end < text.length, lines.count <= Self.maxLines, end - start <= Self.maxLength {
            let next = text.paragraphRange(for: NSRange(location: end, length: 0))
            guard isPipeLine(next, in: text) else { break }
            lines.append(next)
            end = NSMaxRange(next)
        }
        let range = NSRange(location: start, length: end - start)
        var table: NSRange?
        let oversized = lines.count > Self.maxLines || range.length > Self.maxLength
        if !oversized {
            for index in lines.indices.dropFirst() {
                let divider = lines[index]
                guard text.range(of: "-", options: .literal, range: divider).location != NSNotFound,
                      text.substring(with: divider).utf8.allSatisfy({ " \t\r\n|:-".utf8.contains($0) }) else { continue }
                let header = lines[index - 1]
                table = NSRange(location: header.location, length: end - header.location)
                break
            }
        }
        recent = Region(range: range, table: table, oversized: oversized)
        return recent
    }

    func select(_ offset: Int, in text: NSString) {
        guard offset != NSNotFound, offset <= text.length else {
            editing = nil
            return
        }
        if let editing, NSLocationInRange(offset, editing) { return }
        let line = text.paragraphRange(for: NSRange(location: offset, length: 0))
        if let editing, NSLocationInRange(line.location, editing) { return }
        editing = region(at: line, in: text)?.table.flatMap { NSLocationInRange(line.location, $0) ? $0 : nil }
    }

    /// Track the open source block through temporarily incomplete syntax. An
    /// ordinary keystroke in it performs no parsing, measuring or rendering.
    func didEdit(_ text: NSString, range: NSRange, delta: Int) -> NSRange? {
        recent = nil
        let oldEnd = NSMaxRange(range) - delta
        if var block = editing {
            if range.location <= block.location, oldEnd >= NSMaxRange(block) {
                // Replacing the entire table (e.g. Select All, Paste) must not
                // leave the replacement document in a stale source block.
                editing = nil
            } else if range.location >= block.location, oldEnd <= NSMaxRange(block),
                      range.location < NSMaxRange(block) || range.location == text.length - delta {
                block.length += delta
                editing = text.paragraphRange(for: block)
                return nil
            } else if oldEnd <= block.location {
                block.location += delta
                editing = block
            } else if range.location < NSMaxRange(block) {
                editing = nil
            }
        }

        // Undo, paste and programmatic replacements can change a table while
        // the insertion point is elsewhere. Invalidate surviving adjacent rows
        // even when the edit has removed the last pipe in the delimiter.
        guard range.length < text.length else { return nil }
        let lines = text.paragraphRange(for: range)
        var affected: NSRange?
        for offset in [lines.location - 1, NSMaxRange(lines)] where offset >= 0 && offset < text.length {
            let line = text.paragraphRange(for: NSRange(location: offset, length: 0))
            if let adjacent = region(at: line, in: text) {
                affected = NSUnionRange(affected ?? lines, adjacent.range)
            }
        }
        return affected
    }

    func paragraph(_ line: String, range: NSRange, text: NSString) -> NSTextParagraph? {
        if let editing, NSLocationInRange(range.location, editing) {
            return NSTextParagraph(attributedString: MarkdownDocumentRenderer.makeSourceAttributedString(text: line, snapshot: theme))
        }
        guard line.utf8.contains(UInt8(ascii: "|")), var region = region(at: range, in: text),
              let table = region.table, NSLocationInRange(range.location, table) else { return nil }
        if !region.didParse {
            let source = text.substring(with: table).trimmingCharacters(in: .newlines)
            let key = Data(source.utf8) as NSData
            region.didParse = true
            if let cached = previews.object(forKey: key) {
                region.preview = cached
            } else {
                parseCount += 1
                region.preview = LivePreviewTable(source: source, theme: theme)
                if let preview = region.preview {
                    previews.setObject(preview, forKey: key, cost: preview.estimatedCost)
                }
            }
            recent = region
        }
        guard let preview = region.preview else { return nil }
        return LivePreviewMedia.attachmentParagraph(line, range: range, attachment: preview.section(at: range.location - table.location))
    }
}
