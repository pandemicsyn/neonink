import Foundation

/// Linear, script-free HTML text, title, heading, and link extractor for `MCPReadService`.
/// Never invokes WebKit or executes JavaScript; skips `<script>`, `<style>`, `<template>`, and comments.
enum MCPHTMLTextExtractor {
    struct ExtractedHTML: Sendable {
        let title: String
        let headings: [String]
        let visibleLines: [(lineNumber: Int, text: String)]
        let links: [MCPMarkdownSectionParser.ExtractedLink]
    }

    private static let blockBreakTags: Set<String> = [
        "address", "article", "aside", "blockquote", "caption", "dd", "details",
        "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
        "header", "hr", "li", "main", "nav", "ol", "p", "pre", "section",
        "summary", "table", "tbody", "tfoot", "thead", "tr", "ul"
    ]

    private static let headingTags: [String: Int] = [
        "h1": 1, "h2": 2, "h3": 3, "h4": 4, "h5": 5, "h6": 6
    ]

    static func extract(from source: String, fallbackTitle: String) -> ExtractedHTML {
        let scalars = source.unicodeScalars
        let end = scalars.endIndex
        var index = scalars.startIndex
        var currentLine = 1

        var documentTitle: String?
        var firstH1: String?
        var headings: [String] = []
        var visibleLines: [(lineNumber: Int, text: String)] = []
        var links: [MCPMarkdownSectionParser.ExtractedLink] = []

        // Collect context from the same visible text as the document, bounded by source scalars.
        var anchor: (linkIndex: Int, end: String.Index)?
        var anchorText = ""
        func finishAnchor() {
            guard let current = anchor else { return }
            let text = collapseInlineWhitespace(anchorText)
            if !text.isEmpty {
                let link = links[current.linkIndex]
                links[current.linkIndex] = .init(rawHref: link.rawHref, line: link.line, context: String(text.prefix(160)))
            }
            anchor = nil
            anchorText.removeAll(keepingCapacity: true)
        }

        var headDepth = 0
        var templateDepth = 0
        var svgDepth = 0
        var activeHeadingLevel: Int?
        var activeHeadingBuffer = ""
        var currentLineBuffer = ""
        var currentLineStart = 1

        func isVisible() -> Bool {
            headDepth == 0 && templateDepth == 0
        }

        func advanceIndex(_ from: String.UnicodeScalarView.Index, to target: String.UnicodeScalarView.Index) {
            var cursor = from
            while cursor < target {
                if scalars[cursor] == "\n" {
                    currentLine += 1
                }
                cursor = scalars.index(after: cursor)
            }
            index = target
        }

        func separateAnchorWords() {
            if anchor != nil, !anchorText.isEmpty, anchorText.last != " " { anchorText.append(" ") }
        }

        func flushLineBuffer() {
            separateAnchorWords()
            let cleaned = collapseInlineWhitespace(currentLineBuffer)
            if !cleaned.isEmpty {
                visibleLines.append((lineNumber: currentLineStart, text: cleaned))
            }
            currentLineBuffer.removeAll(keepingCapacity: true)
            currentLineStart = currentLine
        }

        func appendVisibleText(_ text: String, lineNumber: Int) {
            guard isVisible(), !text.isEmpty else { return }
            if activeHeadingLevel != nil {
                activeHeadingBuffer.append(text)
            } else {
                if currentLineBuffer.isEmpty {
                    currentLineStart = lineNumber
                }
                currentLineBuffer.append(text)
            }
        }

        func appendSourceText(_ range: Range<String.Index>, lineNumber: Int, decode: Bool = true) {
            guard isVisible() else { return }
            func content(until end: String.Index) -> String {
                let raw = String(scalars[range.lowerBound..<end])
                return decode ? decodeHTMLEntities(raw) : raw
            }
            let text = content(until: range.upperBound)
            if let anchor, range.lowerBound < anchor.end {
                anchorText += range.upperBound <= anchor.end ? text : content(until: anchor.end)
            }
            appendVisibleText(text, lineNumber: lineNumber)
        }

        func flushHeading() {
            guard let level = activeHeadingLevel else { return }
            separateAnchorWords()
            let heading = collapseInlineWhitespace(activeHeadingBuffer)
            if !heading.isEmpty {
                headings.append(heading)
                if level == 1 && firstH1 == nil {
                    firstH1 = heading
                }
                visibleLines.append((lineNumber: currentLine, text: heading))
            }
            activeHeadingLevel = nil
            activeHeadingBuffer.removeAll(keepingCapacity: true)
        }

        while index < end {
            if let anchor, index >= anchor.end { finishAnchor() }
            let scalar = scalars[index]
            if scalar != "<" {
                let textStart = index
                let chunkStartLine = currentLine
                while index < end && scalars[index] != "<" {
                    if scalars[index] == "\n" {
                        currentLine += 1
                    }
                    index = scalars.index(after: index)
                }
                appendSourceText(textStart..<index, lineNumber: chunkStartLine)
                continue
            }

            let tagLine = currentLine
            let next = scalars.index(after: index)
            if next == end {
                appendSourceText(index..<next, lineNumber: tagLine)
                index = end
                break
            }

            let nextScalar = scalars[next]

            // 1. Comments / CDATA / DOCTYPE
            if nextScalar == "!" {
                if matchesLiteral("<!--", at: index, in: scalars) {
                    let afterOpen = scalars.index(index, offsetBy: 4)
                    if let closeStart = findLiteral("-->", from: afterOpen, in: scalars) {
                        let target = scalars.index(closeStart, offsetBy: 3)
                        advanceIndex(index, to: target)
                    } else {
                        advanceIndex(index, to: end)
                    }
                    continue
                }
                if matchesCaseInsensitive("<![cdata[", at: index, in: scalars) {
                    let contentStart = scalars.index(index, offsetBy: 9)
                    if let closeStart = findLiteral("]]>", from: contentStart, in: scalars) {
                        appendSourceText(contentStart..<closeStart, lineNumber: tagLine, decode: false)
                        let target = scalars.index(closeStart, offsetBy: 3)
                        advanceIndex(index, to: target)
                    } else {
                        appendSourceText(contentStart..<end, lineNumber: tagLine, decode: false)
                        advanceIndex(index, to: end)
                    }
                    continue
                }
                let target = advancePastTagEnd(from: next, in: scalars)
                advanceIndex(index, to: target)
                continue
            }

            // 2. Processing instruction
            if nextScalar == "?" {
                let target = advancePastTagEnd(from: next, in: scalars)
                advanceIndex(index, to: target)
                continue
            }

            // 3. Closing tag
            if nextScalar == "/" {
                let nameStart = scalars.index(after: next)
                let (tagName, afterName) = readTagName(from: nameStart, in: scalars)
                let target = advancePastTagEnd(from: afterName, in: scalars)
                advanceIndex(index, to: target)

                switch tagName {
                case "head":
                    headDepth = max(0, headDepth - 1)
                case "template":
                    templateDepth = max(0, templateDepth - 1)
                case "svg":
                    svgDepth = max(0, svgDepth - 1)
                default:
                    guard isVisible() else { continue }
                    if tagName == "a", isTagBoundary(afterName, in: scalars) {
                        finishAnchor()
                    } else if headingTags[tagName] != nil {
                        flushHeading()
                    } else if blockBreakTags.contains(tagName) {
                        flushLineBuffer()
                    } else if tagName == "td" || tagName == "th" {
                        separateAnchorWords()
                        appendVisibleText(" ", lineNumber: tagLine)
                    }
                }
                continue
            }

            // 4. Opening tag
            if isASCIILetter(nextScalar) {
                let (tagName, afterName) = readTagName(from: next, in: scalars)
                let (hrefValue, isSelfClosing, afterTag) = parseTagAttributes(from: afterName, in: scalars)
                advanceIndex(index, to: afterTag)

                if tagName == "script" || tagName == "style" {
                    if !isSelfClosing {
                        let (_, afterClose) = scanRawTextUntilClosingTag(tagName, from: index, in: scalars)
                        advanceIndex(index, to: afterClose)
                    }
                    continue
                }

                if tagName == "title" {
                    if !isSelfClosing {
                        let (rawTitle, afterClose) = scanRawTextUntilClosingTag("title", from: index, in: scalars)
                        advanceIndex(index, to: afterClose)
                        if templateDepth == 0 && svgDepth == 0 && documentTitle == nil {
                            let decoded = collapseInlineWhitespace(decodeHTMLEntities(rawTitle))
                            if !decoded.isEmpty {
                                documentTitle = decoded
                            }
                        }
                    }
                    continue
                }

                switch tagName {
                case "head":
                    if !isSelfClosing { headDepth += 1 }
                case "body":
                    headDepth = 0
                case "template":
                    if !isSelfClosing { templateDepth += 1 }
                case "svg":
                    if !isSelfClosing { svgDepth += 1 }
                case "br":
                    if isVisible() { flushLineBuffer() }
                case "a", "area":
                    guard isVisible(), isTagBoundary(afterName, in: scalars) else { continue }
                    if tagName == "a" { finishAnchor() }
                    if let hrefValue {
                        let decodedHref = decodeHTMLEntities(hrefValue).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !decodedHref.isEmpty {
                            links.append(.init(rawHref: decodedHref, line: tagLine, context: decodedHref))
                            if tagName == "a", !isSelfClosing {
                                let limit = scalars.index(index, offsetBy: 512, limitedBy: end) ?? end
                                anchor = (links.count - 1, limit)
                            }
                        }
                    }
                default:
                    guard isVisible() else { continue }
                    if let level = headingTags[tagName] {
                        if !isSelfClosing {
                            flushLineBuffer()
                            flushHeading()
                            activeHeadingLevel = level
                        }
                    } else if blockBreakTags.contains(tagName) {
                        flushLineBuffer()
                    } else if tagName == "td" || tagName == "th" {
                        separateAnchorWords()
                        appendVisibleText(" ", lineNumber: tagLine)
                    }
                }
                continue
            }

            // 5. Literal `<`
            appendSourceText(index..<next, lineNumber: tagLine)
            advanceIndex(index, to: next)
        }

        finishAnchor()
        flushHeading()
        flushLineBuffer()

        let title = documentTitle ?? firstH1 ?? fallbackTitle
        return ExtractedHTML(
            title: title,
            headings: headings,
            visibleLines: visibleLines,
            links: links
        )
    }

    static func extractLinks(from source: String) -> [MCPMarkdownSectionParser.ExtractedLink] {
        extract(from: source, fallbackTitle: "").links
    }

    // MARK: - Linear Scanner Primitives

    private static func isTagBoundary(_ index: String.Index, in scalars: String.UnicodeScalarView) -> Bool {
        index == scalars.endIndex || scalars[index] == ">" || scalars[index] == "/" || isASCIIWhitespace(scalars[index])
    }

    private static func isASCIILetter(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
    }

    private static func isTagNameScalar(_ scalar: UnicodeScalar) -> Bool {
        isASCIILetter(scalar)
            || (scalar.value >= 48 && scalar.value <= 57)
            || scalar == "-"
            || scalar == ":"
    }

    private static func isASCIIWhitespace(_ scalar: UnicodeScalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{0C}"
    }

    private static func lowercaseASCII(_ scalar: UnicodeScalar) -> UInt32 {
        if scalar.value >= 65 && scalar.value <= 90 {
            return scalar.value + 32
        }
        return scalar.value
    }

    private static func readTagName(
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> (String, String.UnicodeScalarView.Index) {
        var cursor = start
        while cursor < scalars.endIndex && isTagNameScalar(scalars[cursor]) {
            cursor = scalars.index(after: cursor)
        }
        return (String(scalars[start..<cursor]).lowercased(), cursor)
    }

    private static func parseTagAttributes(
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> (href: String?, isSelfClosing: Bool, nextIndex: String.UnicodeScalarView.Index) {
        let end = scalars.endIndex
        var cursor = start
        var hrefValue: String?
        var isSelfClosing = false

        while cursor < end {
            while cursor < end && isASCIIWhitespace(scalars[cursor]) {
                cursor = scalars.index(after: cursor)
            }
            guard cursor < end else { break }

            let scalar = scalars[cursor]
            if scalar == ">" {
                return (hrefValue, isSelfClosing, scalars.index(after: cursor))
            }
            if scalar == "/" {
                let afterSlash = scalars.index(after: cursor)
                if afterSlash < end && scalars[afterSlash] == ">" {
                    isSelfClosing = true
                    return (hrefValue, true, scalars.index(after: afterSlash))
                }
                cursor = afterSlash
                continue
            }

            let nameStart = cursor
            while cursor < end
                && !isASCIIWhitespace(scalars[cursor])
                && scalars[cursor] != "="
                && scalars[cursor] != ">"
                && scalars[cursor] != "/" {
                cursor = scalars.index(after: cursor)
            }
            let attrName = String(scalars[nameStart..<cursor]).lowercased()

            while cursor < end && isASCIIWhitespace(scalars[cursor]) {
                cursor = scalars.index(after: cursor)
            }

            var attrValue: String?
            if cursor < end && scalars[cursor] == "=" {
                cursor = scalars.index(after: cursor)
                while cursor < end && isASCIIWhitespace(scalars[cursor]) {
                    cursor = scalars.index(after: cursor)
                }
                if cursor < end {
                    let quote = scalars[cursor]
                    if quote == "\"" || quote == "'" {
                        cursor = scalars.index(after: cursor)
                        let valStart = cursor
                        while cursor < end && scalars[cursor] != quote {
                            cursor = scalars.index(after: cursor)
                        }
                        attrValue = String(scalars[valStart..<cursor])
                        if cursor < end {
                            cursor = scalars.index(after: cursor)
                        }
                    } else {
                        let valStart = cursor
                        while cursor < end && !isASCIIWhitespace(scalars[cursor]) && scalars[cursor] != ">" {
                            cursor = scalars.index(after: cursor)
                        }
                        attrValue = String(scalars[valStart..<cursor])
                    }
                }
            }

            if attrName == "href", hrefValue == nil, let attrValue {
                hrefValue = attrValue
            }
        }

        return (hrefValue, isSelfClosing, end)
    }

    private static func advancePastTagEnd(
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> String.UnicodeScalarView.Index {
        let end = scalars.endIndex
        var cursor = start
        var quote: UnicodeScalar?

        while cursor < end {
            let scalar = scalars[cursor]
            if let q = quote {
                if scalar == q { quote = nil }
            } else if scalar == "\"" || scalar == "'" {
                quote = scalar
            } else if scalar == ">" {
                return scalars.index(after: cursor)
            }
            cursor = scalars.index(after: cursor)
        }
        return end
    }

    private static func scanRawTextUntilClosingTag(
        _ tagName: String,
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> (content: String, nextIndex: String.UnicodeScalarView.Index) {
        let end = scalars.endIndex
        let needle = "</" + tagName
        var cursor = start

        while cursor < end {
            if scalars[cursor] == "<", matchesCaseInsensitive(needle, at: cursor, in: scalars) {
                let afterName = scalars.index(cursor, offsetBy: needle.unicodeScalars.count)
                if isTagBoundary(afterName, in: scalars) {
                    let content = String(scalars[start..<cursor])
                    let afterClose = advancePastTagEnd(from: afterName, in: scalars)
                    return (content, afterClose)
                }
            }
            cursor = scalars.index(after: cursor)
        }

        return (String(scalars[start..<end]), end)
    }

    private static func matchesLiteral(
        _ literal: String,
        at start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> Bool {
        var cursor = start
        for expected in literal.unicodeScalars {
            guard cursor < scalars.endIndex, scalars[cursor] == expected else { return false }
            cursor = scalars.index(after: cursor)
        }
        return true
    }

    private static func matchesCaseInsensitive(
        _ lowercaseLiteral: String,
        at start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> Bool {
        var cursor = start
        for expected in lowercaseLiteral.unicodeScalars {
            guard cursor < scalars.endIndex, lowercaseASCII(scalars[cursor]) == expected.value else {
                return false
            }
            cursor = scalars.index(after: cursor)
        }
        return true
    }

    private static func findLiteral(
        _ literal: String,
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> String.UnicodeScalarView.Index? {
        var cursor = start
        while cursor < scalars.endIndex {
            if matchesLiteral(literal, at: cursor, in: scalars) {
                return cursor
            }
            cursor = scalars.index(after: cursor)
        }
        return nil
    }

    private static func collapseInlineWhitespace(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !result.isEmpty {
                    pendingSpace = true
                }
            } else {
                if pendingSpace {
                    result.append(" ")
                    pendingSpace = false
                }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let scalars = text.unicodeScalars
        var result = ""
        result.reserveCapacity(text.count)
        var index = scalars.startIndex

        while index < scalars.endIndex {
            if scalars[index] == "&" {
                var semi = scalars.index(after: index)
                var count = 0
                while semi < scalars.endIndex && scalars[semi] != ";" && scalars[semi] != "&" && count < 12 {
                    semi = scalars.index(after: semi)
                    count += 1
                }
                if semi < scalars.endIndex && scalars[semi] == ";" {
                    let entity = String(scalars[scalars.index(after: index)..<semi])
                    if let decoded = decodeSingleEntity(entity) {
                        result.append(decoded)
                        index = scalars.index(after: semi)
                        continue
                    }
                }
            }
            result.unicodeScalars.append(scalars[index])
            index = scalars.index(after: index)
        }
        return result
    }

    private static func decodeSingleEntity(_ entity: String) -> String? {
        if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
            let hex = String(entity.dropFirst(2))
            if let codePoint = UInt32(hex, radix: 16), let scalar = UnicodeScalar(codePoint) {
                return String(scalar)
            }
            return nil
        }
        if entity.hasPrefix("#") {
            let dec = String(entity.dropFirst())
            if let codePoint = UInt32(dec, radix: 10), let scalar = UnicodeScalar(codePoint) {
                return String(scalar)
            }
            return nil
        }
        switch entity.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "mdash": return "—"
        case "ndash": return "–"
        case "hellip": return "…"
        default: return nil
        }
    }
}
