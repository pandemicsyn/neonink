import AppKit

/// Small, line-local display rules for Live. Unrecognized Markdown stays editable as written.
@MainActor
struct LivePreviewMarkup {
    // A pasted data URL or minified file should never monopolize a layout pass.
    static let maxLength = 32 * 1024
    private static let tokens = try! NSRegularExpression(pattern: [
        #"^(?<heading>#{1,6})[ \t]"#,
        #"^[ \t]*(?<bullet>[-*+][ \t])"#,
        #"(?<!\\)`(?<code>[^`\r\n]+)`"#,
        #"(?<!\\)\*\*(?<bold>[^*\r\n]+)\*\*"#,
        #"(?<!\\)\*(?<italic>[^*\r\n]+)\*"#,
        #"(?<![\w\\])_(?<emphasis>[^_\r\n]+)_(?!\w)"#,
        #"(?<!\\)~~(?<strike>[^~\r\n]+)~~"#,
        #"(?<![!\\])\[(?<link>[^\[\]\r\n]+)\]\((?<href>[^()\r\n]+)\)"#
    ].joined(separator: "|"))
    private static let taskPrefix = try! NSRegularExpression(pattern: #"^[ \t]*([-*+][ \t]+\[([ xX]?)\])(?=\s|$)"#)
    private let theme: ResolvedThemeSnapshot
    private let mono: NSFont
    private let bold: NSFont
    private let italic: NSFont
    private let checkbox: NSFont
    private let headingFonts: [NSFont]

    init(theme: ResolvedThemeSnapshot) {
        self.theme = theme
        let size = theme.typography.fontSize
        let typeface = theme.typography.typeface
        mono = .monospacedSystemFont(ofSize: max(11, size * 0.88), weight: .regular)
        bold = typeface.nsFont(size: size, weight: .bold)
        italic = NSFontManager.shared.convert(typeface.nsFont(size: size), toHaveTrait: .italicFontMask)
        checkbox = .systemFont(ofSize: size * 1.2)
        headingFonts = [2.05, 1.52, 1.24, 1.12, 1.04, 1].map { typeface.nsFont(size: size * $0, weight: .bold) }
    }

    func hasSyntax(_ line: String) -> Bool {
        LivePreviewMedia.imagePrefix(in: line) != nil || Self.tokens.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)) != nil
    }

    func task(in line: String) -> (marker: NSRange, state: NSRange, checked: Bool)? {
        guard let match = Self.taskPrefix.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)) else { return nil }
        let state = match.range(at: 2)
        return (match.range(at: 1), state, (line as NSString).substring(with: state).lowercased() == "x")
    }

    func link(in line: String, at offset: Int) -> String? {
        for token in Self.tokens.matches(in: line, range: NSRange(location: 0, length: line.utf16.count)) {
            let label = token.range(withName: "link")
            guard label.location != NSNotFound, NSLocationInRange(offset, label) else { continue }
            return (line as NSString).substring(with: token.range(withName: "href"))
        }
        return nil
    }

    func codeParagraph(storage: NSTextStorage, range: NSRange) -> NSTextParagraph {
        let display = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        display.addAttributes([.font: mono, .backgroundColor: theme.colors.codeBackground.nsColor,
                               .foregroundColor: theme.colors.codeText.nsColor], range: NSRange(location: 0, length: range.length))
        return NSTextParagraph(attributedString: display)
    }

    func paragraph(_ line: String, range: NSRange, storage: NSTextStorage, reveal: Bool) -> NSTextParagraph? {
        let local = NSRange(location: 0, length: range.length)
        let matches = Self.tokens.matches(in: line, range: local)
        guard !matches.isEmpty else { return nil }
        let colors = theme.colors
        let display = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        var headingFont: NSFont?

        func delimiter(_ span: NSRange, bullet: Bool = false) {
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
            let whole = match.range
            let heading = match.range(withName: "heading")
            if heading.location != NSNotFound {
                let level = heading.length - 1
                headingFont = headingFonts[level]
                let ink = theme.useExtendedPalette ? [colors.heading1, colors.heading2, colors.heading3][min(level, 2)] : colors.text
                display.addAttributes([.font: headingFonts[level], .foregroundColor: ink.nsColor], range: local)
                delimiter(whole)
                continue
            }
            let bullet = match.range(withName: "bullet")
            if bullet.location != NSNotFound {
                if let box = task(in: line) {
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
            guard let kind = ["code", "bold", "italic", "emphasis", "strike", "link"].first(where: {
                match.range(withName: $0).location != NSNotFound
            }) else { continue }
            let body = match.range(withName: kind)
            let attributes: [NSAttributedString.Key: Any]
            switch kind {
            case "code":
                attributes = [.font: mono, .backgroundColor: colors.inlineCodeBackground.nsColor,
                              .foregroundColor: colors.inlineCodeText.nsColor]
            case "bold":
                attributes = [.font: headingFont ?? bold]
            case "italic", "emphasis":
                attributes = [.font: headingFont.map { NSFontManager.shared.convert($0, toHaveTrait: .italicFontMask) } ?? italic]
            case "strike":
                attributes = [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
            default:
                attributes = [.foregroundColor: theme.useExtendedPalette ? colors.link.nsColor : colors.accent.nsColor]
            }
            display.addAttributes(attributes, range: body)
            delimiter(NSRange(location: whole.location, length: body.location - whole.location))
            delimiter(NSRange(location: NSMaxRange(body), length: NSMaxRange(whole) - NSMaxRange(body)))
        }
        return NSTextParagraph(attributedString: display)
    }
}
