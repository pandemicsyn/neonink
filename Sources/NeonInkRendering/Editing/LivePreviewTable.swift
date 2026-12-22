import AppKit
import Markdown
import NeonInkCore

/// A display-only table. Offsets are relative to the start of the block so the
/// same preview can survive edits above it or be reused after undo.
final class LivePreviewTable {
    static let maximumRowsPerAttachment = 8

    fileprivate struct Cell {
        let content: NSAttributedString
        let offset: Int
        let width: CGFloat
    }

    fileprivate struct Row {
        let start: Int
        let cells: [Cell]
    }

    private let rows: [Row]
    private let lines: [Substring]

    private var sections: [Int: LivePreviewTableSection] = [:]
    let estimatedCost: Int
    let parsedBodyRowCount: Int

    func section(at offset: Int) -> LivePreviewTableSection? { sections[offset] }

    /// The reader and Live both use swift-markdown's GFM parser. Only parse the
    /// candidate block. Never run a document render, load an image or evaluate HTML.
    @MainActor
    init?(source: String, theme: ResolvedThemeSnapshot, previous: LivePreviewTable? = nil,
          bitmapCache: NSCache<NSImage, NSImage>? = nil) {
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count >= 2 else { return nil }
        let columns = Self.cellOffsets(String(lines[1]))
        guard !columns.isEmpty else { return nil }
        // GFM parses each body line independently under a common header and
        // delimiter. Compare exact bytes because canonically equivalent Unicode
        // can have different UTF-16 offsets. Rebuild on structural changes.
        self.lines = lines
        var parseSource = source
        var parseRows = lines.count - 2
        var unchanged = [Bool](repeating: false, count: lines.count)
        if let previous, lines.count == previous.lines.count,
           lines[0].utf8.elementsEqual(previous.lines[0].utf8),
           lines[1].utf8.elementsEqual(previous.lines[1].utf8) {
            var changed = [lines[0], lines[1]]
            for index in 2..<lines.count {
                if lines[index].utf8.elementsEqual(previous.lines[index].utf8) {
                    unchanged[index] = true
                } else {
                    changed.append(lines[index])
                }
            }
            parseRows = changed.count - 2
            parseSource = changed.joined(separator: "\n")
        }
        parsedBodyRowCount = parseRows
        let document = Markdown.Document(parsing: parseSource, options: [.disableSmartOpts])
        guard document.childCount == 1, let table = document.child(at: 0) as? Markdown.Table,
              table.columnAlignments.count == columns.count,
              table.body.childCount == parsedBodyRowCount else { return nil }

        let alignments = table.columnAlignments.map { alignment -> NSParagraphStyle in
            let style = NSMutableParagraphStyle()
            switch alignment {
            case .right: style.alignment = .right
            case .center: style.alignment = .center
            default: style.alignment = .left
            }
            return style
        }
        let size = theme.typography.fontSize
        let headerFont = NSFont.monospacedDigitSystemFont(ofSize: max(12, 0.92 * size), weight: .semibold)
        let bodyFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(11, 0.88 * size), weight: .regular)
        let color = theme.colors.text.nsColor
        let codeColor = theme.colors.inlineCodeText.nsColor

        func append(_ node: any Markup, to output: NSMutableAttributedString, font: NSFont, depth: Int = 0) -> Bool {
            guard depth <= 32 else { return false }
            if let text = node as? Markdown.Text {
                output.append(NSAttributedString(string: text.string, attributes: [.font: font, .foregroundColor: color]))
            } else if let code = node as? Markdown.InlineCode {
                output.append(NSAttributedString(string: code.code, attributes: [.font: codeFont, .foregroundColor: codeColor]))
            } else if let html = node as? Markdown.InlineHTML {
                output.append(NSAttributedString(string: html.rawHTML, attributes: [.font: font, .foregroundColor: color]))
            } else {
                let start = output.length
                var childFont = font
                if node is Markdown.Strong { childFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
                if node is Markdown.Emphasis { childFont = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                for child in node.children {
                    guard append(child, to: output, font: childFont, depth: depth + 1) else { return false }
                }
                if node is Markdown.Strikethrough {
                    output.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue,
                                        range: NSRange(location: start, length: output.length - start))
                }
            }
            return true
        }

        var rows: [Row] = []
        rows.reserveCapacity(lines.count - 1)
        var body = table.body.rows.makeIterator()
        var idealWidths = [CGFloat](repeating: 0, count: columns.count)
        // Count UTF-16 once per line, including CRLF. Counting from the
        // beginning for every row is quadratic for non-ASCII tables.
        var lineOffset = 0
        for (index, line) in lines.enumerated() {
            defer {
                lineOffset += line.utf16.count
                if line.endIndex != source.endIndex { lineOffset += source[line.endIndex].utf16.count }
            }
            if index == 1 { continue }
            var row: [Cell] = []
            if let previous, unchanged[index] {
                row = previous.rows[index - 1].cells
            } else {
                let cells: [Markdown.Table.Cell]
                if index == 0 {
                    cells = Array(table.head.cells)
                } else {
                    guard let nextRow = body.next() else { return nil }
                    cells = Array(nextRow.cells)
                }
                let offsets = Self.cellOffsets(String(line))
                // GFM drops surplus cells. Never hide text the author just added.
                guard cells.count == columns.count, offsets.count <= cells.count else { return nil }
                for (column, cell) in cells.enumerated() {
                    let content = NSMutableAttributedString()
                    guard append(cell, to: content, font: index == 0 ? headerFont : bodyFont) else { return nil }
                    content.addAttribute(.paragraphStyle, value: alignments[column], range: NSRange(location: 0, length: content.length))
                    let start = column < offsets.count ? offsets[column] : line.utf16.count
                    row.append(Cell(content: content, offset: start, width: ceil(content.size().width) + 2))
                }
            }
            for (column, cell) in row.enumerated() {
                idealWidths[column] = max(idealWidths[column], cell.width)
            }
            rows.append(Row(start: lineOffset, cells: row))
        }
        self.rows = rows
        // Budget the source and attributed strings separately from the
        // bitmaps. A conservative allowance covers a typical formatted cell.
        estimatedCost = source.utf8.count + rows.count * columns.count * 1024
        // Wide tables wrap into much taller rows. Aim for about 64 cells per
        // drawing section, keeping the header and first data row together.
        // All sections share widths and the whole table remains one edit block.
        let sectionRows = min(Self.maximumRowsPerAttachment, max(2, 64 / columns.count))
        for index in stride(from: 0, to: rows.count, by: sectionRows) {
            let end = min(rows.count, index + sectionRows)
            let start = rows[index].start
            sections[start] = LivePreviewTableSection(rows: rows[index..<end], start: start,
                                                      idealWidths: idealWidths, theme: theme,
                                                      bitmapCache: bitmapCache)
        }
    }

    /// GFM source columns are UTF-8 byte offsets, while TextKit uses UTF-16.
    /// Locate the first non-padding character of each cell, including empty cells.
    private static func cellOffsets(_ line: String) -> [Int] {
        let units = Array(line.utf16)
        let pipe = UInt16(UInt8(ascii: "|"))
        var index = 0
        var offsets: [Int] = []
        func skipSpaces() {
            while index < units.count, units[index] == 32 || units[index] == 9 { index += 1 }
        }
        skipSpaces()
        if index < units.count, units[index] == pipe { index += 1 }
        while index < units.count {
            skipSpaces()
            guard index < units.count else { break }
            offsets.append(index)
            while index < units.count, units[index] != pipe {
                if units[index] == 92 { index += 1 } // Escaped character.
                index += 1
            }
            index += 1
        }
        return offsets
    }
}

/// On macOS 27.0 TextKit can position the image at the baseline while giving
/// the line only the height of its font. Reserve the full section explicitly.
/// TextKit reuses a paragraph across resizes, so a wrapping change must also
/// update that reservation when it asks for the paragraph's attributes again.
final class LivePreviewTableParagraph: NSTextParagraph {
    private weak var container: NSTextContainer?
    private let section: LivePreviewTableSection
    private var height: CGFloat
    private var content: NSAttributedString

    init(_ text: NSMutableAttributedString, section: LivePreviewTableSection, container: NSTextContainer?) {
        self.container = container
        self.section = section
        height = section.height(in: container)
        Self.style(text, height: height)
        content = text
        super.init(attributedString: text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var attributedString: NSAttributedString {
        let measured = section.height(in: container)
        if measured != height {
            let text = NSMutableAttributedString(attributedString: content)
            Self.style(text, height: measured)
            content = text
            height = measured
        }
        return content
    }

    private static func style(_ text: NSMutableAttributedString, height: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.minimumLineHeight = height
        // Avoid a visible font descender between adjacent sections.
        text.addAttributes([.font: NSFont.systemFont(ofSize: 1), .paragraphStyle: style],
                           range: NSRange(location: 0, length: text.length))
    }
}

final class LivePreviewTableSection: NSTextAttachment {
    private let rows: ArraySlice<LivePreviewTable.Row>
    private let start: Int
    private let theme: ResolvedThemeSnapshot
    private let idealWidths: [CGFloat]
    private let bitmapCache: NSCache<NSImage, NSImage>?
    private var columnEnds: [CGFloat] = []
    private var rowEnds: [CGFloat] = []

    fileprivate init(rows: ArraySlice<LivePreviewTable.Row>, start: Int, idealWidths: [CGFloat],
                     theme: ResolvedThemeSnapshot, bitmapCache: NSCache<NSImage, NSImage>?) {
        self.rows = rows
        self.start = start
        self.idealWidths = idealWidths
        self.theme = theme
        self.bitmapCache = bitmapCache
        super.init(data: nil, ofType: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func sourceOffset(at point: CGPoint) -> Int {
        let row = rows.startIndex + (rowEnds.firstIndex(where: { point.y < $0 }) ?? rows.count - 1)
        let column = columnEnds.firstIndex(where: { point.x < $0 }) ?? rows[row].cells.count - 1
        return rows[row].start - start + rows[row].cells[column].offset
    }

    fileprivate func height(in container: NSTextContainer?) -> CGFloat {
        guard let container else { return bounds.height }
        let width = container.size.width - 2 * container.lineFragmentPadding
        return sectionBounds(lineWidth: width).height
    }

    override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?,
        proposedLineFragment line: CGRect,
        position: CGPoint
    ) -> CGRect {
        sectionBounds(lineWidth: line.width)
    }

    private func sectionBounds(lineWidth: CGFloat) -> CGRect {
        guard lineWidth.isFinite, lineWidth > 1 else { return .zero }
        let width = max(1, floor(min(1800, lineWidth) - 1))
        if image?.size.width != width { layout(width: width) }
        return CGRect(origin: .zero, size: image?.size ?? .zero)
    }

    /// TextKit can keep sections alive after they scroll away. Give AppKit a
    /// cacheable copy only while the document cache has room for its bitmap.
    override func image(for bounds: CGRect, attributes: [NSAttributedString.Key: Any],
                        location: any NSTextLocation, textContainer: NSTextContainer?) -> NSImage? {
        guard let bitmapCache, let image else { return image }
        let area = image.size.width * image.size.height
        guard area <= 512 * 1024 else { return image } // Draw heavily wrapped sections directly.
        if let cached = bitmapCache.object(forKey: image) { return cached }
        guard let bitmap = image.copy() as? NSImage else { return image }
        bitmap.cacheMode = .default
        bitmapCache.setObject(bitmap, forKey: image, cost: Int(area) * 16) // RGBA at 2×.
        return bitmap
    }

    private func layout(width: CGFloat) {
        let colors = theme.colors
        let count = idealWidths.count
        let average = width / CGFloat(count)
        let inset = min(9, max(2, floor(average / 14)))
        // Fit short values first. Split the remaining space among the wider
        // columns so a paragraph never forces a four-digit number to wrap.
        var widths = idealWidths.map { max($0, min(average, 2.75 * theme.typography.fontSize)) + 2 * inset }
        var left = width
        for (index, column) in widths.indices.sorted(by: { widths[$0] < widths[$1] }).enumerated() {
            widths[column] = min(widths[column], left / CGFloat(count - index))
            left -= widths[column]
        }
        let extra = left / CGFloat(count)
        var x: CGFloat = 0
        columnEnds = widths.map {
            x += $0 + extra
            return x.rounded()
        }

        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        var y: CGFloat = 0
        var labels: [(NSAttributedString, CGRect)] = []
        rowEnds.removeAll(keepingCapacity: true)
        for row in rows {
            var height = ceil(theme.typography.fontSize * 1.2)
            for (column, cell) in row.cells.enumerated() {
                let left = column == 0 ? 0 : columnEnds[column - 1]
                let available = max(1, columnEnds[column] - left - 2 * inset)
                let size = NSSize(width: available, height: .greatestFiniteMagnitude)
                let measured = ceil(cell.content.boundingRect(with: size, options: options).height)
                height = max(height, measured)
                labels.append((cell.content, CGRect(x: left + inset, y: y + 6, width: available, height: measured)))
            }
            y += height + 12
            rowEnds.append(y)
        }
        let header = start == 0 ? colors.tableHeaderBackground.nsColor : nil
        let rule = colors.tableBorder.nsColor
        let ends = rowEnds
        let size = NSSize(width: width, height: y)
        let rendered = NSImage(size: size, flipped: true) { _ in
            if let header {
                header.setFill()
                NSRect(x: 0, y: 0, width: width, height: ends[0]).fill()
            }
            rule.setFill()
            for end in ends { NSRect(x: 0, y: end - 1, width: width, height: 1).fill() }
            let clip = NSGraphicsContext.current?.cgContext.boundingBoxOfClipPath ?? CGRect(origin: .zero, size: size)
            for (text, frame) in labels where frame.intersects(clip) { text.draw(with: frame, options: options) }
            return true
        }
        rendered.cacheMode = .never
        image = rendered
        bounds = CGRect(origin: .zero, size: size)
    }
}
