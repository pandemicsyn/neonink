import AppKit
import NeonInkCore

/// Find standalone pipe tables only where TextKit requests paragraphs.
/// No table index or document-wide parse is needed when opening a note.
@MainActor
final class LivePreviewTables {
    private struct Region {
        var range: NSRange
        var table: NSRange?
        var didParse = false
        var preview: LivePreviewTable?
    }

    private let theme: ResolvedThemeSnapshot
    private let previews = NSCache<NSData, LivePreviewTable>()
    private let bitmaps = NSCache<NSImage, NSImage>()
    private var recent: Region?
    private var plainLine: NSRange?
    private var beforeEdit: (location: Int, preview: LivePreviewTable)?
    private(set) var editing: NSRange?
    private(set) var parseCount = 0

    init(theme: ResolvedThemeSnapshot) {
        self.theme = theme
        previews.countLimit = 16
        previews.totalCostLimit = 32 * 1024 * 1024
        bitmaps.totalCostLimit = 32 * 1024 * 1024
    }

    func reset() {
        plainLine = nil
        recent = nil
        beforeEdit = nil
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
        var first = line
        while first.location > 0 {
            let previous = text.paragraphRange(for: NSRange(location: first.location - 1, length: 0))
            guard isPipeLine(previous, in: text) else { break }
            first = previous
        }
        // Only keep the header offset. A long pipe-delimited run should not
        // allocate an array of source ranges just to find a delimiter.
        var header: Int?
        var row = first
        while NSMaxRange(row) < text.length {
            let next = text.paragraphRange(for: NSRange(location: NSMaxRange(row), length: 0))
            guard isPipeLine(next, in: text) else { break }
            if header == nil, text.range(of: "-", options: .literal, range: next).location != NSNotFound,
               text.substring(with: next).utf8.allSatisfy({ " \t\r\n|:-".utf8.contains($0) }) {
                header = row.location
            }
            row = next
        }
        let end = NSMaxRange(row)
        recent = Region(range: NSRange(location: first.location, length: end - first.location),
                        table: header.map { NSRange(location: $0, length: end - $0) })
        return recent
    }

    func select(_ offset: Int, in text: NSString) {
        plainLine = nil
        guard offset != NSNotFound, offset <= text.length else {
            editing = nil
            return
        }
        if let editing, NSLocationInRange(offset, editing) { return }
        let line = text.paragraphRange(for: NSRange(location: offset, length: 0))
        if let editing, NSLocationInRange(line.location, editing) { return }
        let region = region(at: line, in: text)
        if region == nil { plainLine = line }
        editing = region?.table.flatMap { NSLocationInRange(line.location, $0) ? $0 : nil }
    }

    /// Track the open source block through temporarily incomplete syntax. An
    /// ordinary keystroke in it performs no parsing, measuring or rendering.
    func didEdit(_ text: NSString, range: NSRange, delta: Int) -> NSRange? {
        let prior = recent
        recent = nil
        let oldLine = plainLine
        plainLine = nil
        let oldEnd = NSMaxRange(range) - delta
        if var block = editing {
            if range.location <= block.location, oldEnd >= NSMaxRange(block) {
                // Replacing the entire table (e.g. Select All, Paste) must not
                // leave the replacement document in a stale source block.
                editing = nil
            } else if range.location >= block.location, oldEnd <= NSMaxRange(block),
                      range.location < NSMaxRange(block) || range.location == text.length - delta {
                if prior?.table == block, let preview = prior?.preview {
                    beforeEdit = (block.location, preview)
                }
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

        beforeEdit = nil
        // Undo, paste and programmatic replacements can change a table while
        // the insertion point is elsewhere. Invalidate surviving adjacent rows
        // even when the edit has removed the last pipe in the delimiter.
        guard range.length < text.length else { return nil }
        let lines = text.paragraphRange(for: range)
        // A caption can touch the grid without belonging to it. If this
        // remains a single pipe-free paragraph, its neighbors are unchanged.
        // For deletion/replacement we must also know the original line was
        // plain. Otherwise deleting a delimiter's last pipe needs a refresh.
        let knownPlain = oldLine.map {
            $0.location == lines.location && $0.length + delta == lines.length && oldEnd <= NSMaxRange($0)
        } ?? false
        if oldEnd == range.location || knownPlain, !isPipeLine(lines, in: text),
           text.rangeOfCharacter(from: .newlines, options: [], range: range).location == NSNotFound {
            plainLine = lines
            recent = prior
            if let prior, oldEnd <= prior.range.location {
                recent?.range.location += delta
                recent?.table?.location += delta
            }
            return nil
        }
        var affected: NSRange?
        for offset in [lines.location - 1, NSMaxRange(lines)] where offset >= 0 && offset < text.length {
            let line = text.paragraphRange(for: NSRange(location: offset, length: 0))
            if let adjacent = region(at: line, in: text) {
                affected = NSUnionRange(affected ?? lines, adjacent.range)
            }
        }
        return affected
    }

    /// Resolve the end of a grid before restoring a visible caret below it.
    /// Cover the viewport and TextKit's lookahead, plus one partial section.
    func tailRange(of block: NSRange, in text: NSString, viewportHeight: CGFloat) -> NSRange {
        let rowHeight = ceil(theme.typography.fontSize * 1.2) + 12
        let count = Int(ceil(2 * viewportHeight / rowHeight)) + LivePreviewTable.maximumRowsPerAttachment
        let end = NSMaxRange(block)
        var start = end
        for _ in 0..<count {
            guard start > block.location else { break }
            start = text.paragraphRange(for: NSRange(location: start - 1, length: 0)).location
        }
        return NSRange(location: start, length: end - start)
    }

    func paragraph(_ line: String, range: NSRange, text: NSString, container: NSTextContainer?) -> NSTextParagraph? {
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
                let previous = beforeEdit?.location == table.location ? beforeEdit?.preview : nil
                region.preview = LivePreviewTable(source: source, theme: theme, previous: previous, bitmapCache: bitmaps)
                if let preview = region.preview {
                    previews.setObject(preview, forKey: key, cost: preview.estimatedCost)
                }
            }
            beforeEdit = nil
            recent = region
        }
        guard let preview = region.preview else { return nil }
        let section = preview.section(at: range.location - table.location)
        return LivePreviewMedia.attachmentParagraph(line, range: range, attachment: section, container: container)
    }
}
