import AppKit
import Markdown
import NeonInkCore

/// Small, line-local display rules for Live. Unrecognized Markdown stays editable as written.
@MainActor
struct LivePreviewMarkup {
    // A pasted data URL or minified file should never monopolize a layout pass.
    static let maxLength = 32 * 1024
    private enum Kind {
        case heading(Int), bullet, code, bold, italic, strike, link(String)
    }

    private struct Token {
        let kind: Kind
        let span: NSRange
        let body: NSRange
    }

    private final class ParsedLine {
        let tokens: [Token]
        init(_ tokens: [Token]) { self.tokens = tokens }
    }

    private let parsed = NSCache<NSData, ParsedLine>()
    private static let markers = Set("#*+-[_`~".utf8)
    private static let taskPrefix = try! NSRegularExpression(pattern: #"^[ \t]*([-*+][ \t]+\[([ xX]?)\])(?=\s|$)"#)
    private let theme: ResolvedThemeSnapshot
    private let syntax: LiveCodeSyntax
    private let mono: NSFont
    private let bold: NSFont
    private let italic: NSFont
    private let checkbox: NSFont
    private let headingFonts: [NSFont]
    /// The note's library path. Without it, nothing can open a model link.
    private let document: String?
    private let bulletWidth: CGFloat

    init(theme: ResolvedThemeSnapshot, document: String? = nil) {
        self.theme = theme
        syntax = LiveCodeSyntax(theme: theme)
        self.document = document
        parsed.countLimit = 512
        parsed.totalCostLimit = 4 * 1024 * 1024
        let size = theme.typography.fontSize
        let typeface = theme.typography.typeface
        mono = .monospacedSystemFont(ofSize: max(11, size * 0.88), weight: .regular)
        bold = typeface.nsFont(size: size, weight: .bold)
        italic = NSFontManager.shared.convert(typeface.nsFont(size: size), toHaveTrait: .italicFontMask)
        checkbox = .systemFont(ofSize: size * 1.2)
        bulletWidth = ceil(NSAttributedString(string: "• ", attributes: [.font: typeface.nsFont(size: size)]).size().width)
        headingFonts = [2.05, 1.52, 1.24, 1.12, 1.04, 1].map { typeface.nsFont(size: size * $0, weight: .bold) }
    }

    /// Parse just the requested line. The same source ranges drive both
    /// display and hit testing, including escaped and balanced destinations.
    private func tokens(in line: String) -> [Token] {
        guard line.utf8.contains(where: Self.markers.contains) else { return [] }
        let key = Data(line.utf8) as NSData
        if let entry = parsed.object(forKey: key) { return entry.tokens }
        let document = Markdown.Document(parsing: line, options: [.disableSmartOpts])
        let source = line as NSString
        let bytes = line.utf8
        var result: [Token] = []

        // swift-markdown uses one-based UTF-8 columns. TextKit indexes UTF-16.
        func span(_ node: any Markup) -> NSRange? {
            guard let bounds = node.range, bounds.lowerBound.line == 1, bounds.upperBound.line == 1,
                  bounds.lowerBound.column >= 1, bounds.upperBound.column > bounds.lowerBound.column,
                  let start = bytes.index(bytes.startIndex, offsetBy: bounds.lowerBound.column - 1, limitedBy: bytes.endIndex),
                  let end = bytes.index(bytes.startIndex, offsetBy: bounds.upperBound.column - 1, limitedBy: bytes.endIndex),
                  let a = String.Index(start, within: line), let b = String.Index(end, within: line) else { return nil }
            return NSRange(a..<b, in: line)
        }

        func visit(_ node: any Markup, depth: Int, insideLink: Bool = false) {
            if !insideLink, let text = node as? Markdown.Text, let range = span(node) {
                let raw = source.substring(with: range)
                for tag in TagLink.sourceMatches(raw, displayed: text.string) {
                    let span = NSRange(location: range.location + tag.range.location, length: tag.range.length)
                    result.append(Token(kind: .link(tag.href), span: span, body: span))
                }
                for wiki in WikiLink.matches(raw) {
                    func shift(_ r: NSRange) -> NSRange { NSRange(location: r.location + range.location, length: r.length) }
                    result.append(Token(kind: .link(wiki.href), span: shift(wiki.span), body: shift(wiki.body)))
                }
            }
            guard depth < 32, !(node is Markdown.Text || node is Markdown.Image || node is Markdown.CodeBlock) else { return }
            if let whole = span(node) {
                if let heading = node as? Markdown.Heading, (1...6).contains(heading.level) {
                    let marker = NSRange(location: whole.location, length: heading.level + 1)
                    if NSMaxRange(marker) <= source.length,
                       [9, 32].contains(source.character(at: NSMaxRange(marker) - 1)),
                       source.substring(with: marker).hasPrefix(String(repeating: "#", count: heading.level)) {
                        result.append(Token(kind: .heading(heading.level), span: marker, body: whole))
                    }
                } else if node is Markdown.UnorderedList, whole.length >= 2 {
                    let marker = NSRange(location: whole.location, length: 2)
                    result.append(Token(kind: .bullet, span: marker, body: whole))
                } else if node is Markdown.InlineCode {
                    let count = source.substring(with: whole).prefix(while: { $0 == "`" }).count
                    if count > 0, whole.length > 2 * count {
                        let body = NSRange(location: whole.location + count, length: whole.length - 2 * count)
                        result.append(Token(kind: .code, span: whole, body: body))
                    }
                } else if node.childCount > 0, let first = node.child(at: 0).flatMap(span),
                          let last = node.child(at: node.childCount - 1).flatMap(span) {
                    let body = NSUnionRange(first, last)
                    let kind: Kind?
                    switch node {
                    case is Markdown.Strong: kind = .bold
                    case is Markdown.Emphasis: kind = .italic
                    case is Markdown.Strikethrough: kind = .strike
                    case let link as Markdown.Link where source.character(at: whole.location) == 91:
                        kind = link.destination.map { .link($0) }
                    default: kind = nil
                    }
                    if let kind, NSIntersectionRange(body, whole) == body {
                        result.append(Token(kind: kind, span: whole, body: body))
                    }
                }
            }
            for child in node.children { visit(child, depth: depth + 1, insideLink: insideLink || node is Markdown.Link) }
        }

        for child in document.children { visit(child, depth: 0) }
        parsed.setObject(ParsedLine(result), forKey: key, cost: key.length + result.count * 96)
        return result
    }

    /// Read an indented line in its list. On its own, four spaces would look like code.
    private func tokens(in line: String, context: LivePreviewLists.Context?) -> [Token] {
        guard let context else { return tokens(in: line) }
        guard context != .code else { return [] }
        let indent = Self.indent(line)
        func shift(_ range: NSRange) -> NSRange { NSRange(location: range.location + indent, length: range.length) }
        return tokens(in: String(decoding: line.utf8.dropFirst(indent), as: UTF8.self)).compactMap { token in
            if case .text = context {
                switch token.kind {
                case .heading, .bullet: return nil
                default: break
                }
            }
            return Token(kind: token.kind, span: shift(token.span), body: shift(token.body))
        }
    }

    private static func indent(_ line: String) -> Int {
        line.utf8.prefix(while: { $0 == 32 || $0 == 9 }).count
    }

    func hasSyntax(_ line: String, context: LivePreviewLists.Context? = nil) -> Bool {
        LivePreviewMedia.imagePrefix(in: line) != nil || !tokens(in: line, context: context).isEmpty
    }

    struct TaskBox {
        let marker: NSRange
        let state: NSRange
        let checked: Bool

        func containsBracketOffset(_ offset: Int) -> Bool {
            (state.location - 1...NSMaxRange(state)).contains(offset)
        }
    }

    func task(in line: String, context: LivePreviewLists.Context? = nil) -> TaskBox? {
        switch context {
        case .item: break
        case nil where !Self.isIndentedCode(line): break
        default: return nil
        }
        guard let match = Self.taskPrefix.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)) else { return nil }
        let state = match.range(at: 2)
        return TaskBox(marker: match.range(at: 1), state: state, checked: (line as NSString).substring(with: state).lowercased() == "x")
    }

    func link(in line: String, at offset: Int, context: LivePreviewLists.Context? = nil) -> String? {
        for token in tokens(in: line, context: context) {
            if case .link(let destination) = token.kind, NSLocationInRange(offset, token.body) {
                return destination
            }
        }
        return nil
    }

    /// Includes both edges, so the link is found as soon as it has been inserted.
    /// Two links that touch share an edge, so both can match.
    func modelLinks(in line: String, at offset: Int, context: LivePreviewLists.Context? = nil) -> [LivePreviewModelLink] {
        guard let document else { return [] }
        return tokens(in: line, context: context).compactMap { token in
            guard case .link(let href) = token.kind, (token.span.location...NSMaxRange(token.span)).contains(offset),
                  let name = LivePreviewModelLink.name(of: href, from: document) else { return nil }
            return LivePreviewModelLink(href: href, name: name, range: token.span)
        }
    }

    static func isIndentedCode(_ line: String) -> Bool {
        line.hasPrefix("    ") || line.prefix(4).drop(while: { $0 == " " }).first == "\t"
    }

    func codeParagraph(storage: NSTextStorage, range: NSRange, language: String? = nil) -> NSTextParagraph {
        let display = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        display.addAttributes([.font: mono, .backgroundColor: theme.colors.codeBackground.nsColor,
                               .foregroundColor: theme.colors.codeText.nsColor], range: NSRange(location: 0, length: range.length))
        if let language { syntax.apply(to: display, language: language) }
        return NSTextParagraph(attributedString: display)
    }

    /// The leading edge of a nested line. Two spaces, four spaces and a tab
    /// all mean one step, as they do in Read. Other lines keep their whitespace.
    private func column(_ context: LivePreviewLists.Context?) -> CGFloat? {
        let step = theme.typography.fontSize
        switch context {
        case .item(let parents) where parents > 0: return CGFloat(parents) * step
        case .text(let parents) where parents > 0, .heading(let parents) where parents > 0:
            return CGFloat(parents - 1) * step + bulletWidth
        default: return nil
        }
    }

    /// Resize the whitespace itself. Every source character keeps its own
    /// position for the caret, and the line stays put when its markers appear.
    private func align(_ display: NSMutableAttributedString, to column: CGFloat, indent: Int) {
        let prefix = NSRange(location: 0, length: indent)
        let text = display.string as NSString
        let existing = display.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.headIndent = column
        let lastTab = text.range(of: "\t", options: .backwards, range: prefix)
        if lastTab.location == NSNotFound {
            // Kerning is shared with the next character. Leave the last space
            // alone so it absorbs that, then measure where the text starts.
            let sized = NSRange(location: 0, length: max(1, indent - 1))
            func start(kern: CGFloat) -> CGFloat {
                display.addAttribute(.kern, value: kern, range: sized)
                let sample = NSRange(location: 0, length: min(display.length, indent + 1))
                return CTLineGetOffsetForStringIndex(CTLineCreateWithAttributedString(display.attributedSubstring(from: sample)), indent, nil)
            }
            let natural = start(kern: 0), change = start(kern: 1) - natural
            display.addAttribute(.kern, value: change > 0 ? (column - natural) / change : 0, range: sized)
        } else {
            let spaces = NSRange(location: NSMaxRange(lastTab), length: indent - NSMaxRange(lastTab))
            let edge = max(1, column - display.attributedSubstring(from: spaces).size().width)
            let tabs = (0...lastTab.location).count(where: { text.character(at: $0) == 9 })
            style.tabStops = (1...tabs).map { NSTextTab(textAlignment: .natural, location: edge * CGFloat($0) / CGFloat(tabs)) }
        }
        display.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: display.length))
    }

    func paragraph(_ line: String, range: NSRange, storage: NSTextStorage, reveal: Bool, caret: Int? = nil,
                   context: LivePreviewLists.Context? = nil) -> NSTextParagraph? {
        let local = NSRange(location: 0, length: range.length)
        let matches = tokens(in: line, context: context)
        let column = column(context)
        guard !matches.isEmpty || column != nil else { return nil }
        let colors = theme.colors
        let display = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        if let column { align(display, to: column, indent: Self.indent(line)) }

        func delimiter(_ span: NSRange, bullet: Bool = false) {
            guard span.length > 0 else { return }
            if reveal {
                display.addAttribute(.foregroundColor, value: colors.mutedText.nsColor, range: span)
            } else {
                // Word joiners preserve every UTF-16 position, including non-ASCII URLs.
                display.replaceCharacters(in: span, with: bullet ? "• " : String(repeating: "\u{2060}", count: span.length))
            }
        }

        func indentWrappedLines(after prefix: NSRange) {
            // Align a wrapped item with its text, even if the source marker
            // has collapsed into a single checkbox or bullet.
            let end = NSMaxRange(prefix)
            guard end < local.length, end <= 32 else { return }
            let existing = display.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            let span = NSRange(location: 0, length: end)
            style.headIndent = ceil(display.attributedSubstring(from: span).size().width)
            display.addAttribute(.paragraphStyle, value: style, range: local)
        }

        for match in matches {
            let whole = match.span
            if case .heading(let number) = match.kind {
                let level = number - 1
                let ink = theme.useExtendedPalette ? [colors.heading1, colors.heading2, colors.heading3][min(level, 2)] : colors.text
                // The whitespace in front of a nested heading is already sized.
                let start = column == nil ? 0 : whole.location
                display.addAttributes([.font: headingFonts[level], .foregroundColor: ink.nsColor],
                                      range: NSRange(location: start, length: local.length - start))
                delimiter(whole)
                continue
            }
            if case .bullet = match.kind {
                let bullet = match.span
                if let box = task(in: line, context: context), box.marker.location == bullet.location {
                    if let caret, box.containsBracketOffset(caret) {
                        delimiter(box.marker)
                        continue
                    }
                    let glyph = (box.checked ? "☑" : "☐") + String(repeating: "\u{2060}", count: box.marker.length - 1)
                    display.replaceCharacters(in: box.marker, with: glyph)
                    display.addAttributes([.font: checkbox, .foregroundColor: box.checked ? colors.accent.nsColor : colors.mutedText.nsColor],
                                          range: NSRange(location: box.marker.location, length: 1))
                    let end = NSMaxRange(box.marker)
                    if end < local.length, (line as NSString).character(at: end) == 32 {
                        indentWrappedLines(after: NSRange(location: 0, length: end + 1))
                    }
                } else {
                    delimiter(bullet, bullet: true)
                    indentWrappedLines(after: bullet)
                }
                continue
            }
            let body = match.body
            let attributes: [NSAttributedString.Key: Any]
            switch match.kind {
            case .code:
                attributes = [.font: mono, .backgroundColor: colors.inlineCodeBackground.nsColor,
                              .foregroundColor: colors.inlineCodeText.nsColor]
            case .bold, .italic:
                let font = display.attribute(.font, at: body.location, effectiveRange: nil) as? NSFont
                if case .bold = match.kind {
                    attributes = [.font: font.map { NSFontManager.shared.convert($0, toHaveTrait: .boldFontMask) } ?? bold]
                } else {
                    attributes = [.font: font.map { NSFontManager.shared.convert($0, toHaveTrait: .italicFontMask) } ?? italic]
                }
            case .strike:
                attributes = [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
            case .link:
                attributes = [.foregroundColor: colors.readerLink(useExtendedPalette: theme.useExtendedPalette).nsColor]
            case .heading, .bullet:
                continue
            }
            display.addAttributes(attributes, range: body)
            delimiter(NSRange(location: whole.location, length: body.location - whole.location))
            delimiter(NSRange(location: NSMaxRange(body), length: NSMaxRange(whole) - NSMaxRange(body)))
            if !reveal, let document, body.location > whole.location, case .link(let href) = match.kind,
               LivePreviewModelLink.name(of: href, from: document) != nil {
                let bracket = NSRange(location: whole.location, length: 1)
                let font = display.attribute(.font, at: body.location, effectiveRange: nil) as? NSFont ?? bold
                let color = colors.readerLink(useExtendedPalette: theme.useExtendedPalette).nsColor
                display.replaceCharacters(in: bracket, with: "\u{fffc}")
                display.addAttribute(.attachment, value: ModelLinkIcon(font: font, color: color), range: bracket)
                display.addAttribute(.toolTip, value: ModelLinkIcon.help, range: NSUnionRange(bracket, body))
            }
        }
        return NSTextParagraph(attributedString: display)
    }
}
