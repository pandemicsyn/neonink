import Foundation
import Markdown

/// Byte-accurate UTF-8 Markdown section parser, revision-bound section ID codec,
/// and code-aware Markdown link extractor for `MCPReadService`.
enum MCPMarkdownSectionParser {
    struct UTF8Line: Sendable {
        let lineNumber: Int
        let startByte: Int
        let contentEndByte: Int
        let endByte: Int
        let text: String
    }

    struct ParsedDocument: Sendable {
        let revision: String
        let text: String
        let lines: [UTF8Line]
        let title: String
        let sections: [MCPOutlineSection]
    }

    struct ExtractedLink: Equatable, Sendable {
        let rawHref: String
        let line: Int
        let context: String
    }

    // MARK: - Public Internal Entry Points

    static func parse(
        data: Data,
        fallbackTitle: String,
        pathForError: String = ""
    ) throws -> ParsedDocument {
        guard let fullText = String(data: data, encoding: .utf8) else {
            throw MCPReadError.invalidUTF8(path: pathForError)
        }
        let revision = DocumentRevisionHasher.sha256Hex(data: data)
        let lines = splitUTF8Lines(data: data)
        let rawHeadings = extractHeadings(from: lines)
        let sections = buildOutlineSections(
            rawHeadings: rawHeadings,
            lines: lines,
            totalBytes: data.count,
            revision: revision
        )

        let firstH1 = sections.first(where: { $0.level == 1 })?.title
        let title = firstH1 ?? fallbackTitle

        return ParsedDocument(
            revision: revision,
            text: fullText,
            lines: lines,
            title: title,
            sections: sections
        )
    }

    /// Resolves an opaque, revision-bound `sectionID` to its exact UTF-8 byte range in `data`.
    static func resolveSection(
        in data: Data,
        sectionID: String,
        pathForError: String = ""
    ) throws -> (section: MCPOutlineSection, revision: String) {
        let token = try decodeSectionID(sectionID)
        let actualRevision = DocumentRevisionHasher.sha256Hex(data: data)

        if token.revision != actualRevision {
            throw MCPReadError.staleRevision(
                expectedRevision: token.revision,
                actualRevision: actualRevision
            )
        }

        let parsed = try parse(data: data, fallbackTitle: "", pathForError: pathForError)
        guard parsed.sections.indices.contains(token.index) else {
            throw MCPReadError.invalidSectionID("Section identifier does not match any section in the document.")
        }

        let section = parsed.sections[token.index]
        guard section.byteStart == token.byteStart,
              section.byteEnd == token.byteEnd,
              section.sectionID == sectionID else {
            throw MCPReadError.invalidSectionID("Section identifier does not match document structure.")
        }

        return (section, actualRevision)
    }

    /// Extracts local link targets from Markdown source while ignoring code fences,
    /// indented code blocks, inline code spans, YAML frontmatter, and HTML comments.
    static func extractLinks(from lines: [UTF8Line]) -> [ExtractedLink] {
        guard !lines.isEmpty else { return [] }

        let activeLines = nonCodeLines(from: lines)

        // Pass 1: collect reference link definitions `[label]: destination`
        var refDefinitions: [String: String] = [:]
        var refDefLineNumbers = Set<Int>()
        for line in activeLines {
            if let (label, dest) = parseReferenceLinkDefinition(line.text) {
                let normalizedLabel = normalizeReferenceLabel(label)
                if !normalizedLabel.isEmpty && refDefinitions[normalizedLabel] == nil {
                    refDefinitions[normalizedLabel] = dest
                    refDefLineNumbers.insert(line.lineNumber)
                }
            }
        }

        // Pass 2: extract inline links, reference links, and inline HTML anchor tags.
        var results: [ExtractedLink] = []
        for line in activeLines {
            if refDefLineNumbers.contains(line.lineNumber) {
                continue
            }
            let context = makeContextSnippet(from: line.text)
            let stripped = maskInlineCodeAndHTMLComments(in: line.text)
            let hrefs = extractLinksFromLine(stripped, refDefinitions: refDefinitions)
            for href in hrefs {
                results.append(
                    ExtractedLink(
                        rawHref: href,
                        line: line.lineNumber,
                        context: context
                    )
                )
            }
        }
        return results
    }

    // MARK: - Section ID Codec (Opaque & Revision-Bound)

    private struct SectionToken: Equatable {
        let revision: String
        let index: Int
        let byteStart: Int
        let byteEnd: Int
    }

    private static let tokenPrefix = "sec_"

    private static func encodeSectionID(
        revision: String,
        index: Int,
        byteStart: Int,
        byteEnd: Int
    ) -> String {
        let payload = "v1:\(revision):\(index):\(byteStart):\(byteEnd)"
        let encoded = Data(payload.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return tokenPrefix + encoded
    }

    private static func decodeSectionID(_ sectionID: String) throws -> SectionToken {
        guard sectionID.hasPrefix(tokenPrefix) else {
            throw MCPReadError.invalidSectionID("Malformed section identifier.")
        }
        let body = String(sectionID.dropFirst(tokenPrefix.count))
        guard !body.isEmpty else {
            throw MCPReadError.invalidSectionID("Malformed section identifier.")
        }

        var base64 = body
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 2 {
            base64 += "=="
        } else if remainder == 3 {
            base64 += "="
        } else if remainder == 1 {
            throw MCPReadError.invalidSectionID("Malformed section identifier.")
        }

        guard let decodedData = Data(base64Encoded: base64),
              let payload = String(data: decodedData, encoding: .utf8) else {
            throw MCPReadError.invalidSectionID("Malformed section identifier.")
        }

        let parts = payload.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 5,
              parts[0] == "v1",
              isValidLowercaseSHA256(parts[1]),
              let index = Int(parts[2]), index >= 0,
              let byteStart = Int(parts[3]), byteStart >= 0,
              let byteEnd = Int(parts[4]), byteEnd > byteStart else {
            throw MCPReadError.invalidSectionID("Malformed section identifier.")
        }

        return SectionToken(
            revision: String(parts[1]),
            index: index,
            byteStart: byteStart,
            byteEnd: byteEnd
        )
    }

    private static func isValidLowercaseSHA256(_ value: Substring) -> Bool {
        guard value.count == 64 else { return false }
        for byte in value.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isLowerHex = byte >= 0x61 && byte <= 0x66
            if !isDigit && !isLowerHex {
                return false
            }
        }
        return true
    }

    // MARK: - UTF-8 Byte Line Splitting

    static func splitUTF8Lines(data: Data) -> [UTF8Line] {
        guard !data.isEmpty else { return [] }
        let bytes = Array(data)
        let count = bytes.count

        // Skip leading UTF-8 BOM (EF BB BF) so line 1 starts cleanly after the BOM
        // and replacing section 0 preserves any BOM prefix intact.
        var cursor = 0
        if count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            cursor = 3
        }
        guard cursor < count else { return [] }

        var lines: [UTF8Line] = []
        lines.reserveCapacity(max(16, count / 48))

        var lineStart = cursor
        var lineNumber = 1

        while cursor < count {
            let byte = bytes[cursor]
            if byte == 0x0A || byte == 0x0D { // \n or \r
                let contentEnd = cursor
                if byte == 0x0D && cursor + 1 < count && bytes[cursor + 1] == 0x0A {
                    cursor += 2
                } else {
                    cursor += 1
                }
                let text = String(decoding: bytes[lineStart..<contentEnd], as: UTF8.self)
                lines.append(
                    UTF8Line(
                        lineNumber: lineNumber,
                        startByte: lineStart,
                        contentEndByte: contentEnd,
                        endByte: cursor,
                        text: text
                    )
                )
                lineNumber += 1
                lineStart = cursor
            } else {
                cursor += 1
            }
        }

        if lineStart < count {
            let text = String(decoding: bytes[lineStart..<count], as: UTF8.self)
            lines.append(
                UTF8Line(
                    lineNumber: lineNumber,
                    startByte: lineStart,
                    contentEndByte: count,
                    endByte: count,
                    text: text
                )
            )
        }

        return lines
    }

    // MARK: - Heading & Block Structure Scanning

    private struct RawHeading {
        let level: Int
        let title: String
        let startByte: Int
        let startLine: Int
        let headingEndLine: Int
    }

    private static func extractHeadings(from lines: [UTF8Line]) -> [RawHeading] {
        guard !lines.isEmpty else { return [] }

        let startIndex = yamlFrontmatterEndIndex(in: lines).map { $0 + 1 } ?? 0
        guard startIndex < lines.count else { return [] }

        // Join normalized LF lines from after any YAML frontmatter so 1-based line numbers
        // reported by cmark-gfm map 1-to-1 onto `lines[startIndex...]`, preserving exact
        // original UTF-8 byte offsets across LF, CRLF, bare CR, and leading UTF-8 BOM.
        let bodySource = lines[startIndex...].map(\.text).joined(separator: "\n")
        let document = Document(parsing: bodySource, options: [.disableSmartOpts])

        var headings: [RawHeading] = []
        for child in document.children {
            guard let heading = child as? Heading,
                  let range = heading.range else {
                continue
            }

            let rawStartIndex = startIndex + range.lowerBound.line - 1
            let endLineIndex = startIndex + range.upperBound.line - 1
            guard lines.indices.contains(rawStartIndex),
                  lines.indices.contains(endLineIndex),
                  rawStartIndex <= endLineIndex else {
                continue
            }

            var startLineIndex = rawStartIndex
            if startLineIndex + 1 < endLineIndex {
                // cmark-gfm retains a Setext heading's start_line on any immediately preceding
                // link reference definitions (including multi-line labels, next-line destinations,
                // and next-line/multi-line titles) stripped from the same paragraph buffer.
                startLineIndex = advancePastSetextLeadingReferenceDefinitions(
                    in: lines,
                    from: rawStartIndex,
                    beforeUnderlineIndex: endLineIndex
                )
            }

            let startLine = lines[startLineIndex]
            let endLine = lines[endLineIndex]
            headings.append(
                RawHeading(
                    level: heading.level,
                    title: extractHeadingTitle(from: heading),
                    startByte: startLine.startByte,
                    startLine: startLine.lineNumber,
                    headingEndLine: endLine.lineNumber
                )
            )
        }

        return headings
    }

    /// Mirrors cmark-gfm's `resolve_reference_link_definitions` over the paragraph lines
    /// preceding a Setext underline (`lines[rawStartIndex..<endLineIndex]`) so the heading's
    /// start line advances past single-line and multi-line link reference definitions without
    /// altering real multiline Setext headings.
    private static func advancePastSetextLeadingReferenceDefinitions(
        in lines: [UTF8Line],
        from rawStartIndex: Int,
        beforeUnderlineIndex endLineIndex: Int
    ) -> Int {
        guard rawStartIndex + 1 < endLineIndex else { return rawStartIndex }

        let firstUTF8 = lines[rawStartIndex].text.utf8
        var firstNonSpace = firstUTF8.startIndex
        while firstNonSpace < firstUTF8.endIndex,
              firstUTF8[firstNonSpace] == 0x20 || firstUTF8[firstNonSpace] == 0x09 {
            firstNonSpace = firstUTF8.index(after: firstNonSpace)
        }
        guard firstNonSpace < firstUTF8.endIndex else { return rawStartIndex }

        let firstByte = firstUTF8[firstNonSpace]
        let startsWithLinkDef = firstByte == 0x5B // '['
        let startsWithAttrDef: Bool
        if firstByte == 0x5E { // '^'
            let nextIdx = firstUTF8.index(after: firstNonSpace)
            startsWithAttrDef = nextIdx < firstUTF8.endIndex && firstUTF8[nextIdx] == 0x5B
        } else {
            startsWithAttrDef = false
        }
        guard startsWithLinkDef || startsWithAttrDef else { return rawStartIndex }

        // Build the exact leading-whitespace-stripped LF paragraph buffer cmark-gfm inspects.
        var buffer: [UInt8] = []
        var estimatedBytes = 0
        for idx in rawStartIndex..<endLineIndex {
            estimatedBytes += lines[idx].text.utf8.count + 1
        }
        buffer.reserveCapacity(estimatedBytes)

        for idx in rawStartIndex..<endLineIndex {
            let utf8 = lines[idx].text.utf8
            var start = utf8.startIndex
            while start < utf8.endIndex, utf8[start] == 0x20 || utf8[start] == 0x09 {
                start = utf8.index(after: start)
            }
            buffer.append(contentsOf: utf8[start...])
            buffer.append(0x0A)
        }

        var pos = 0
        while pos < buffer.count {
            if buffer[pos] == 0x5B, // '['
               let nextPos = consumeReferenceLinkDefinition(in: buffer, from: pos) {
                pos = nextPos
                continue
            }
            if buffer[pos] == 0x5E, // '^'
               pos + 1 < buffer.count,
               buffer[pos + 1] == 0x5B, // '['
               let nextPos = consumeReferenceAttributeDefinition(in: buffer, from: pos) {
                pos = nextPos
                continue
            }
            break
        }

        guard pos > 0 else { return rawStartIndex }
        var consumedLines = 0
        for idx in 0..<pos where buffer[idx] == 0x0A {
            consumedLines += 1
        }

        guard consumedLines > 0, rawStartIndex + consumedLines < endLineIndex else {
            return rawStartIndex
        }
        return rawStartIndex + consumedLines
    }

    private static func consumeReferenceLinkDefinition(in bytes: [UInt8], from start: Int) -> Int? {
        guard var cursor = scanReferenceLabel(in: bytes, from: start, isAttributeLabel: false),
              cursor < bytes.count,
              bytes[cursor] == 0x3A else { // ':'
            return nil
        }
        cursor += 1

        skipReferenceSPNL(&cursor, in: bytes)
        guard let afterDestination = scanReferenceDestination(in: bytes, from: cursor) else {
            return nil
        }
        cursor = afterDestination

        let beforeTitle = cursor
        skipReferenceSPNL(&cursor, in: bytes)
        var matchedTitle = false
        if cursor != beforeTitle,
           let afterTitle = scanReferenceTitle(in: bytes, from: cursor) {
            cursor = afterTitle
            matchedTitle = true
        } else {
            cursor = beforeTitle
        }

        skipReferenceInlineSpaces(&cursor, in: bytes)
        if cursor < bytes.count && bytes[cursor] == 0x0A {
            return cursor + 1
        }

        if matchedTitle {
            cursor = beforeTitle
            skipReferenceInlineSpaces(&cursor, in: bytes)
            if cursor < bytes.count && bytes[cursor] == 0x0A {
                return cursor + 1
            }
        }
        return nil
    }

    private static func consumeReferenceAttributeDefinition(in bytes: [UInt8], from start: Int) -> Int? {
        guard var cursor = scanReferenceLabel(in: bytes, from: start, isAttributeLabel: true),
              cursor < bytes.count,
              bytes[cursor] == 0x3A else { // ':'
            return nil
        }
        cursor += 1

        skipReferenceSPNL(&cursor, in: bytes)
        let attrStart = cursor
        while cursor < bytes.count && bytes[cursor] != 0x0A && bytes[cursor] != 0x0D {
            cursor += 1
        }
        guard cursor > attrStart else { return nil }
        if cursor < bytes.count && bytes[cursor] == 0x0A {
            return cursor + 1
        }
        return nil
    }

    private static func scanReferenceLabel(
        in bytes: [UInt8],
        from start: Int,
        isAttributeLabel: Bool
    ) -> Int? {
        var cursor = start
        if isAttributeLabel {
            guard cursor < bytes.count && bytes[cursor] == 0x5E else { return nil } // '^'
            cursor += 1
        }
        guard cursor < bytes.count && bytes[cursor] == 0x5B else { return nil } // '['
        cursor += 1

        let contentStart = cursor
        var length = 0
        while cursor < bytes.count {
            let b = bytes[cursor]
            if b == 0x5B || b == 0x5D { // '[' or ']'
                break
            }
            if b == 0x5C { // '\\'
                cursor += 1
                length += 1
                if cursor < bytes.count && isASCIIPunctuationByte(bytes[cursor]) {
                    cursor += 1
                    length += 1
                }
            } else {
                cursor += 1
                length += 1
            }
            if length > 1000 { // MAX_LINK_LABEL_LENGTH in swift-cmark
                return nil
            }
        }

        guard cursor < bytes.count && bytes[cursor] == 0x5D else { return nil } // ']'
        let hasNonSpace = bytes[contentStart..<cursor].contains { !isCMarkSpaceByte($0) }
        guard hasNonSpace else { return nil }
        return cursor + 1
    }

    private static func scanReferenceDestination(in bytes: [UInt8], from start: Int) -> Int? {
        var cursor = start
        guard cursor < bytes.count else { return nil }

        if bytes[cursor] == 0x3C { // '<'
            cursor += 1
            var closed = false
            while cursor < bytes.count {
                let b = bytes[cursor]
                if b == 0x3E { // '>'
                    cursor += 1
                    closed = true
                    break
                } else if b == 0x5C { // '\\'
                    cursor += 2
                } else if b == 0x0A || b == 0x3C { // '\n' or '<'
                    return nil
                } else {
                    cursor += 1
                }
            }
            guard closed && cursor < bytes.count else { return nil }
            return cursor
        }

        var parenDepth = 0
        while cursor < bytes.count {
            let b = bytes[cursor]
            if b == 0x5C && cursor + 1 < bytes.count && isASCIIPunctuationByte(bytes[cursor + 1]) {
                cursor += 2
            } else if b == 0x28 { // '('
                parenDepth += 1
                cursor += 1
                if parenDepth > 32 {
                    return nil
                }
            } else if b == 0x29 { // ')'
                if parenDepth == 0 {
                    break
                }
                parenDepth -= 1
                cursor += 1
            } else if isCMarkSpaceByte(b) {
                if cursor == start {
                    return nil
                }
                break
            } else {
                cursor += 1
            }
        }

        guard cursor < bytes.count && cursor > start else { return nil }
        return cursor
    }

    private static func scanReferenceTitle(in bytes: [UInt8], from start: Int) -> Int? {
        guard start < bytes.count else { return nil }
        let opener = bytes[start]
        let closer: UInt8
        let disallowOpener: Bool
        switch opener {
        case 0x22: // '"'
            closer = 0x22
            disallowOpener = false
        case 0x27: // '\''
            closer = 0x27
            disallowOpener = false
        case 0x28: // '('
            closer = 0x29 // ')'
            disallowOpener = true
        default:
            return nil
        }

        var cursor = start + 1
        while cursor < bytes.count {
            let b = bytes[cursor]
            if b == 0x5C && cursor + 1 < bytes.count && isASCIIPunctuationByte(bytes[cursor + 1]) {
                cursor += 2
            } else if b == closer {
                return cursor + 1
            } else if disallowOpener && b == opener {
                return nil
            } else {
                cursor += 1
            }
        }
        return nil
    }

    private static func skipReferenceInlineSpaces(_ cursor: inout Int, in bytes: [UInt8]) {
        while cursor < bytes.count && (bytes[cursor] == 0x20 || bytes[cursor] == 0x09) {
            cursor += 1
        }
    }

    private static func skipReferenceSPNL(_ cursor: inout Int, in bytes: [UInt8]) {
        skipReferenceInlineSpaces(&cursor, in: bytes)
        if cursor < bytes.count && bytes[cursor] == 0x0A {
            cursor += 1
            skipReferenceInlineSpaces(&cursor, in: bytes)
        }
    }

    private static func isCMarkSpaceByte(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func isASCIIPunctuationByte(_ byte: UInt8) -> Bool {
        (byte >= 0x21 && byte <= 0x2F)
            || (byte >= 0x3A && byte <= 0x40)
            || (byte >= 0x5B && byte <= 0x60)
            || (byte >= 0x7B && byte <= 0x7E)
    }

    private static func extractHeadingTitle(from heading: Heading) -> String {
        var buffer = ""
        for child in heading.children {
            appendPlainText(from: child, into: &buffer)
        }
        let collapsed = buffer
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            .joined(separator: " ")
        return collapsed.isEmpty ? "Untitled Heading" : collapsed
    }

    private static func appendPlainText(from markup: Markup, into buffer: inout String) {
        if let text = markup as? Markdown.Text {
            buffer.append(text.string)
        } else if let inlineCode = markup as? InlineCode {
            buffer.append(inlineCode.code)
        } else if markup is SoftBreak || markup is LineBreak {
            buffer.append(" ")
        } else if let inlineHTML = markup as? InlineHTML {
            buffer.append(inlineHTML.rawHTML)
        } else if let customInline = markup as? CustomInline {
            buffer.append(customInline.text)
        } else if let symbolLink = markup as? SymbolLink {
            if let destination = symbolLink.destination {
                buffer.append(destination)
            }
        } else {
            for child in markup.children {
                appendPlainText(from: child, into: &buffer)
            }
        }
    }

    private static func buildOutlineSections(
        rawHeadings: [RawHeading],
        lines: [UTF8Line],
        totalBytes: Int,
        revision: String
    ) -> [MCPOutlineSection] {
        guard !rawHeadings.isEmpty else { return [] }

        let lastDocLine = lines.last?.lineNumber ?? 1
        var lineByNumber: [Int: UTF8Line] = [:]
        lineByNumber.reserveCapacity(lines.count)
        for line in lines {
            lineByNumber[line.lineNumber] = line
        }

        var sections: [MCPOutlineSection] = []
        sections.reserveCapacity(rawHeadings.count)

        var stack: [(level: Int, title: String, sectionID: String)] = []
        var slugCounts: [String: Int] = [:]
        var pathCounts: [[String]: Int] = [:]

        for index in 0..<rawHeadings.count {
            let current = rawHeadings[index]
            let byteStart = current.startByte

            var byteEnd = totalBytes
            var endLine = lastDocLine

            if index + 1 < rawHeadings.count {
                for nextIndex in (index + 1)..<rawHeadings.count {
                    let candidate = rawHeadings[nextIndex]
                    if candidate.level <= current.level {
                        byteEnd = candidate.startByte
                        endLine = max(current.headingEndLine, candidate.startLine - 1)
                        break
                    }
                }
            }

            let sectionID = encodeSectionID(
                revision: revision,
                index: index,
                byteStart: byteStart,
                byteEnd: byteEnd
            )

            while let last = stack.last, last.level >= current.level {
                stack.removeLast()
            }
            let parentSectionID = stack.last?.sectionID
            stack.append((level: current.level, title: current.title, sectionID: sectionID))

            let headingPath = stack.map(\.title)
            let normalizedPath = headingPath.map { UTF16TextUtilities.normalizeForMatching($0) }
            let occurrenceIndex = pathCounts[normalizedPath, default: 0]
            pathCounts[normalizedPath] = occurrenceIndex + 1

            let baseSlug = OutlineHeading.makeSlug(from: current.title)
            let slugCount = slugCounts[baseSlug, default: 0]
            slugCounts[baseSlug] = slugCount + 1
            let uniqueSlug = slugCount == 0 ? baseSlug : "\(baseSlug)-\(slugCount)"

            // Preview scans immediate body lines before the next heading of any level.
            let immediateBodyEndLine: Int
            if index + 1 < rawHeadings.count {
                immediateBodyEndLine = min(endLine, rawHeadings[index + 1].startLine - 1)
            } else {
                immediateBodyEndLine = endLine
            }
            let preview = extractSectionPreview(
                fromLine: current.headingEndLine + 1,
                throughLine: immediateBodyEndLine,
                lineByNumber: lineByNumber
            )

            sections.append(
                MCPOutlineSection(
                    sectionID: sectionID,
                    index: index,
                    level: current.level,
                    title: current.title,
                    slug: uniqueSlug,
                    headingPath: headingPath,
                    occurrenceIndex: occurrenceIndex,
                    parentSectionID: parentSectionID,
                    line: current.startLine,
                    endLine: endLine,
                    byteStart: byteStart,
                    byteEnd: byteEnd,
                    preview: preview
                )
            )
        }

        return sections
    }

    private static func extractSectionPreview(
        fromLine startLine: Int,
        throughLine endLine: Int,
        lineByNumber: [Int: UTF8Line]
    ) -> String {
        guard startLine <= endLine else { return "" }
        for lineNumber in startLine...endLine {
            guard let line = lineByNumber[lineNumber] else { continue }
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if parseFenceOpening(line.text) != nil { continue }
            if isThematicBreak(line.text) { continue }
            return String(trimmed.prefix(120))
        }
        return ""
    }

    // MARK: - CommonMark Line Classifiers

    /// Returns the closing line index (0-based) if lines start with valid YAML frontmatter.
    private static func yamlFrontmatterEndIndex(in lines: [UTF8Line]) -> Int? {
        guard lines.count >= 3 else { return nil }
        let firstTrimmed = lines[0].text.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard firstTrimmed == "---" else { return nil }

        var hasMappingLine = false
        var expectingIndentedValue = false
        var flowStack: [Character] = []
        var activeQuote: Character?
        var blockScalarParentIndent: Int?

        for idx in 1..<lines.count {
            let raw = lines[idx].text
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))

            if let parentIndent = blockScalarParentIndent {
                if trimmed.isEmpty {
                    continue
                }
                if leadingIndentWidth(raw) > parentIndent {
                    continue
                }
                blockScalarParentIndent = nil
            }

            if trimmed == "---" || trimmed == "..." {
                return (hasMappingLine && flowStack.isEmpty && activeQuote == nil) ? idx : nil
            }

            if !flowStack.isEmpty {
                if activeQuote == nil && (trimmed.isEmpty || trimmed.hasPrefix("#")) {
                    continue
                }
                guard scanFlowCollectionLine(
                    trimmed[...],
                    flowStack: &flowStack,
                    activeQuote: &activeQuote
                ) else {
                    return nil
                }
                continue
            }

            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }

            let isIndented = raw.hasPrefix(" ") || raw.hasPrefix("\t")
            let isSequenceItem = trimmed == "-" || trimmed.hasPrefix("- ")
            if isIndented || isSequenceItem {
                guard inspectIndentedOrSequenceYAMLLine(
                    raw: raw,
                    trimmed: trimmed,
                    expectingIndentedValue: &expectingIndentedValue,
                    flowStack: &flowStack,
                    activeQuote: &activeQuote,
                    blockScalarParentIndent: &blockScalarParentIndent
                ) else {
                    return nil
                }
                continue
            }

            if let valueStart = yamlMappingValueStartIndex(in: trimmed) {
                hasMappingLine = true
                expectingIndentedValue = false
                let valueSlice = trimmed[valueStart...]
                if isYAMLBlockScalarHeader(valueSlice) {
                    blockScalarParentIndent = 0
                } else if let flowStart = yamlFlowCollectionStartIndex(in: valueSlice) {
                    guard scanFlowCollectionLine(
                        valueSlice[flowStart...],
                        flowStack: &flowStack,
                        activeQuote: &activeQuote
                    ) else {
                        return nil
                    }
                } else if isEmptyYAMLValue(valueSlice) {
                    expectingIndentedValue = true
                }
                continue
            }

            // Non-YAML line encountered before closing delimiter: treat initial `---` as a thematic break.
            return nil
        }
        return nil
    }

    private static func inspectIndentedOrSequenceYAMLLine(
        raw: String,
        trimmed: String,
        expectingIndentedValue: inout Bool,
        flowStack: inout [Character],
        activeQuote: inout Character?,
        blockScalarParentIndent: inout Int?
    ) -> Bool {
        let wasExpectingIndentedValue = expectingIndentedValue
        expectingIndentedValue = false

        var cursor = trimmed.startIndex
        var strippedSequenceMarker = false
        while cursor < trimmed.endIndex, trimmed[cursor] == "-" {
            let next = trimmed.index(after: cursor)
            if next == trimmed.endIndex {
                strippedSequenceMarker = true
                cursor = next
                break
            }
            if trimmed[next] == " " || trimmed[next] == "\t" {
                strippedSequenceMarker = true
                cursor = next
                while cursor < trimmed.endIndex, trimmed[cursor] == " " || trimmed[cursor] == "\t" {
                    cursor = trimmed.index(after: cursor)
                }
                continue
            }
            break
        }

        let itemBody = String(trimmed[cursor...])
        if itemBody.isEmpty || itemBody.hasPrefix("#") {
            if strippedSequenceMarker {
                expectingIndentedValue = true
            }
            return true
        }

        if let valueStart = yamlMappingValueStartIndex(in: itemBody) {
            let valueSlice = itemBody[valueStart...]
            if isYAMLBlockScalarHeader(valueSlice) {
                blockScalarParentIndent = leadingIndentWidth(raw)
            } else if let flowStart = yamlFlowCollectionStartIndex(in: valueSlice) {
                return scanFlowCollectionLine(
                    valueSlice[flowStart...],
                    flowStack: &flowStack,
                    activeQuote: &activeQuote
                )
            } else if isEmptyYAMLValue(valueSlice) {
                expectingIndentedValue = true
            }
            return true
        }

        if strippedSequenceMarker || wasExpectingIndentedValue {
            let bodySlice = itemBody[...]
            if isYAMLBlockScalarHeader(bodySlice) {
                blockScalarParentIndent = leadingIndentWidth(raw)
                return true
            }
            if let flowStart = yamlFlowCollectionStartIndex(in: bodySlice) {
                return scanFlowCollectionLine(
                    bodySlice[flowStart...],
                    flowStack: &flowStack,
                    activeQuote: &activeQuote
                )
            }
        }

        return true
    }

    private static func yamlMappingValueStartIndex(in trimmed: String) -> String.Index? {
        guard let firstChar = trimmed.first else { return nil }

        // Quoted YAML mapping keys (e.g. `"og:title": Plan`, `'author.name': Alice`).
        if firstChar == "\"" || firstChar == "'" {
            guard let afterQuote = scanQuotedYAMLKeyEnd(in: trimmed, quote: firstChar) else {
                return nil
            }
            var cursor = afterQuote
            while cursor < trimmed.endIndex, trimmed[cursor] == " " || trimmed[cursor] == "\t" {
                cursor = trimmed.index(after: cursor)
            }
            guard cursor < trimmed.endIndex, trimmed[cursor] == ":" else {
                return nil
            }
            let afterColon = trimmed.index(after: cursor)
            guard afterColon == trimmed.endIndex || trimmed[afterColon] == " " || trimmed[afterColon] == "\t" else {
                return nil
            }
            return afterColon
        }

        // Unquoted YAML mapping keys (e.g. `author.name: Alice`, `$schema: ...`, `@context: ...`, `k8s.io/app: core`).
        guard let colonIdx = findYAMLMappingColonIndex(in: trimmed), colonIdx > trimmed.startIndex else {
            return nil
        }
        let key = trimmed[..<colonIdx].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard let firstScalar = key.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(firstScalar)
              || firstScalar == "_"
              || firstScalar == "$"
              || firstScalar == "@" else {
            return nil
        }
        for scalar in key.unicodeScalars {
            let allowed = CharacterSet.alphanumerics.contains(scalar)
                || scalar == "_"
                || scalar == "$"
                || scalar == "@"
                || scalar == "-"
                || scalar == "."
                || scalar == "/"
                || scalar == " "
                || scalar == "+"
                || scalar == ":"
            if !allowed {
                return nil
            }
        }
        return trimmed.index(after: colonIdx)
    }

    private static func isEmptyYAMLValue(_ value: Substring) -> Bool {
        let trimmed = value.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        return trimmed.isEmpty || trimmed.hasPrefix("#")
    }

    private static func skipYAMLNodeProperties(in slice: Substring) -> Substring.Index {
        var idx = slice.startIndex
        while idx < slice.endIndex {
            while idx < slice.endIndex, slice[idx] == " " || slice[idx] == "\t" {
                idx = slice.index(after: idx)
            }
            guard idx < slice.endIndex, slice[idx] == "&" || slice[idx] == "!" else {
                break
            }
            while idx < slice.endIndex, slice[idx] != " " && slice[idx] != "\t" {
                idx = slice.index(after: idx)
            }
        }
        return idx
    }

    private static func yamlFlowCollectionStartIndex(in value: Substring) -> Substring.Index? {
        let idx = skipYAMLNodeProperties(in: value)
        guard idx < value.endIndex, value[idx] == "[" || value[idx] == "{" else {
            return nil
        }
        return idx
    }

    private static func isYAMLBlockScalarHeader(_ value: Substring) -> Bool {
        var idx = skipYAMLNodeProperties(in: value)
        guard idx < value.endIndex, value[idx] == "|" || value[idx] == ">" else {
            return false
        }
        idx = value.index(after: idx)

        var sawChomp = false
        var sawIndent = false
        while idx < value.endIndex {
            let ch = value[idx]
            if !sawChomp && (ch == "-" || ch == "+") {
                sawChomp = true
                idx = value.index(after: idx)
            } else if !sawIndent && ch >= "1" && ch <= "9" {
                sawIndent = true
                idx = value.index(after: idx)
            } else {
                break
            }
        }

        if idx == value.endIndex {
            return true
        }
        guard value[idx] == " " || value[idx] == "\t" else {
            return false
        }
        while idx < value.endIndex, value[idx] == " " || value[idx] == "\t" {
            idx = value.index(after: idx)
        }
        return idx == value.endIndex || value[idx] == "#"
    }

    private static func scanFlowCollectionLine(
        _ slice: Substring,
        flowStack: inout [Character],
        activeQuote: inout Character?
    ) -> Bool {
        var idx = slice.startIndex
        var prevWasWhitespace = true
        var canStartQuotedScalar = true
        var didObserveFlow = !flowStack.isEmpty

        while idx < slice.endIndex {
            let ch = slice[idx]

            if let quote = activeQuote {
                if quote == "\"" {
                    if ch == "\\" {
                        let next = slice.index(after: idx)
                        if next < slice.endIndex {
                            idx = slice.index(after: next)
                        } else {
                            idx = slice.endIndex
                        }
                        continue
                    }
                    if ch == "\"" {
                        activeQuote = nil
                        prevWasWhitespace = false
                        canStartQuotedScalar = false
                    }
                } else {
                    if ch == "'" {
                        let next = slice.index(after: idx)
                        if next < slice.endIndex && slice[next] == "'" {
                            idx = slice.index(after: next)
                            continue
                        }
                        activeQuote = nil
                        prevWasWhitespace = false
                        canStartQuotedScalar = false
                    }
                }
                idx = slice.index(after: idx)
                continue
            }

            if ch == " " || ch == "\t" {
                prevWasWhitespace = true
                canStartQuotedScalar = true
                idx = slice.index(after: idx)
                continue
            }

            if ch == "#" && prevWasWhitespace {
                break
            }

            if flowStack.isEmpty && didObserveFlow {
                return false
            }

            if (ch == "\"" || ch == "'") && canStartQuotedScalar {
                activeQuote = ch
                prevWasWhitespace = false
                canStartQuotedScalar = false
                idx = slice.index(after: idx)
                continue
            }

            if ch == "[" || ch == "{" {
                flowStack.append(ch)
                didObserveFlow = true
                prevWasWhitespace = false
                canStartQuotedScalar = true
            } else if ch == "]" || ch == "}" {
                let expectedOpener: Character = ch == "]" ? "[" : "{"
                guard flowStack.last == expectedOpener else {
                    return false
                }
                flowStack.removeLast()
                prevWasWhitespace = false
                canStartQuotedScalar = false
            } else if ch == "," || ch == ":" || ch == "?" {
                prevWasWhitespace = false
                canStartQuotedScalar = true
            } else {
                prevWasWhitespace = false
                canStartQuotedScalar = false
            }

            idx = slice.index(after: idx)
        }

        return true
    }

    private static func leadingIndentWidth(_ text: String) -> Int {
        var count = 0
        for ch in text {
            if ch == " " || ch == "\t" {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    private static func scanQuotedYAMLKeyEnd(in text: String, quote: Character) -> String.Index? {
        var idx = text.index(after: text.startIndex)
        let contentStart = idx
        while idx < text.endIndex {
            let ch = text[idx]
            if quote == "\"" {
                if ch == "\\" {
                    let next = text.index(after: idx)
                    guard next < text.endIndex else { return nil }
                    idx = text.index(after: next)
                    continue
                }
                if ch == "\"" {
                    return idx > contentStart ? text.index(after: idx) : nil
                }
            } else {
                if ch == "'" {
                    let next = text.index(after: idx)
                    if next < text.endIndex && text[next] == "'" {
                        idx = text.index(after: next)
                        continue
                    }
                    return idx > contentStart ? text.index(after: idx) : nil
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func findYAMLMappingColonIndex(in text: String) -> String.Index? {
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == ":" {
                let next = text.index(after: idx)
                if next == text.endIndex || text[next] == " " || text[next] == "\t" {
                    return idx
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func leadingASCIIPoolSpaces(_ text: String) -> (count: Int, remainder: Substring)? {
        var count = 0
        var idx = text.startIndex
        while idx < text.endIndex && text[idx] == " " {
            count += 1
            if count > 3 {
                return nil
            }
            idx = text.index(after: idx)
        }
        if idx < text.endIndex && text[idx] == "\t" {
            return nil
        }
        return (count, text[idx...])
    }

    private static func isIndentedCodeLine(_ text: String) -> Bool {
        leadingASCIIPoolSpaces(text) == nil
    }

    private static func parseFenceOpening(_ text: String) -> (char: Character, length: Int)? {
        guard let (_, remainder) = leadingASCIIPoolSpaces(text),
              let first = remainder.first,
              first == "`" || first == "~" else {
            return nil
        }
        let runLength = remainder.prefix(while: { $0 == first }).count
        guard runLength >= 3 else { return nil }
        let info = remainder.dropFirst(runLength)
        // CommonMark §4.5: backtick fence info strings cannot contain backticks.
        if first == "`" && info.contains("`") {
            return nil
        }
        return (first, runLength)
    }

    private static func isFenceClosing(_ text: String, activeChar: Character, activeLength: Int) -> Bool {
        guard let (_, remainder) = leadingASCIIPoolSpaces(text),
              remainder.first == activeChar else {
            return false
        }
        let runLength = remainder.prefix(while: { $0 == activeChar }).count
        guard runLength >= activeLength else { return false }
        let trailing = remainder.dropFirst(runLength)
        return trailing.allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func startsHTMLCommentBlock(_ text: String) -> Bool {
        guard let (_, remainder) = leadingASCIIPoolSpaces(text) else { return false }
        return remainder.hasPrefix("<!--")
    }

    private static func closesHTMLCommentOnSameLine(_ text: String) -> Bool {
        guard let openRange = text.range(of: "<!--") else { return true }
        return text[openRange.upperBound...].contains("-->")
    }

    private static func isThematicBreak(_ text: String) -> Bool {
        guard let (_, remainder) = leadingASCIIPoolSpaces(text),
              let first = remainder.first,
              first == "-" || first == "*" || first == "_" else {
            return false
        }
        var markerCount = 0
        for ch in remainder {
            if ch == first {
                markerCount += 1
            } else if ch != " " && ch != "\t" {
                return false
            }
        }
        return markerCount >= 3
    }

    private static func unescapeMarkdownPunctuation(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count && isASCIIPunctuation(chars[i + 1]) {
                out.append(chars[i + 1])
                i += 2
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    private static func isASCIIPunctuation(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 0x21 && v <= 0x2F)
            || (v >= 0x3A && v <= 0x40)
            || (v >= 0x5B && v <= 0x60)
            || (v >= 0x7B && v <= 0x7E)
    }

    // MARK: - Link Extraction Helpers

    private static func nonCodeLines(from lines: [UTF8Line]) -> [UTF8Line] {
        let startIndex = yamlFrontmatterEndIndex(in: lines).map { $0 + 1 } ?? 0
        var active: [UTF8Line] = []
        active.reserveCapacity(lines.count)

        var activeFenceChar: Character?
        var activeFenceLength = 0
        var inHTMLCommentBlock = false
        var previousLineWasBlank = true

        for idx in startIndex..<lines.count {
            let line = lines[idx]

            if let fenceChar = activeFenceChar {
                if isFenceClosing(line.text, activeChar: fenceChar, activeLength: activeFenceLength) {
                    activeFenceChar = nil
                    activeFenceLength = 0
                }
                previousLineWasBlank = false
                continue
            }

            if inHTMLCommentBlock {
                if line.text.contains("-->") {
                    inHTMLCommentBlock = false
                }
                previousLineWasBlank = false
                continue
            }

            if line.text.trimmingCharacters(in: .whitespaces).isEmpty {
                previousLineWasBlank = true
                continue
            }

            if let opening = parseFenceOpening(line.text) {
                activeFenceChar = opening.char
                activeFenceLength = opening.length
                previousLineWasBlank = false
                continue
            }

            if startsHTMLCommentBlock(line.text) {
                if !closesHTMLCommentOnSameLine(line.text) {
                    inHTMLCommentBlock = true
                }
                previousLineWasBlank = false
                continue
            }

            // Indented code blocks occur after a blank line (or start of doc) with 4+ spaces or leading tab.
            if previousLineWasBlank && isIndentedCodeLine(line.text) {
                continue
            }

            previousLineWasBlank = false
            active.append(line)
        }

        return active
    }

    private static func maskInlineCodeAndHTMLComments(in text: String) -> String {
        let chars = Array(text)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0

        while i < chars.count {
            // Backslash escape: preserve next character outside code
            if chars[i] == "\\" && i + 1 < chars.count {
                out.append(chars[i])
                out.append(chars[i + 1])
                i += 2
                continue
            }

            // Inline HTML comment `<!-- ... -->`
            if chars[i] == "<"
                && i + 3 < chars.count
                && chars[i + 1] == "!"
                && chars[i + 2] == "-"
                && chars[i + 3] == "-" {
                var j = i + 4
                var foundEnd = false
                while j + 2 < chars.count {
                    if chars[j] == "-" && chars[j + 1] == "-" && chars[j + 2] == ">" {
                        j += 3
                        foundEnd = true
                        break
                    }
                    j += 1
                }
                out.append(" ")
                i = foundEnd ? j : chars.count
                continue
            }

            // Inline code span (matching run of backticks)
            if chars[i] == "`" {
                var tickCount = 0
                while i + tickCount < chars.count && chars[i + tickCount] == "`" {
                    tickCount += 1
                }
                var search = i + tickCount
                var closeStart: Int?
                while search < chars.count {
                    if chars[search] == "`" {
                        var run = 0
                        while search + run < chars.count && chars[search + run] == "`" {
                            run += 1
                        }
                        if run == tickCount {
                            closeStart = search
                            break
                        }
                        search += run
                    } else {
                        search += 1
                    }
                }
                if let closeStart {
                    out.append(" ")
                    i = closeStart + tickCount
                } else {
                    for _ in 0..<tickCount {
                        out.append("`")
                    }
                    i += tickCount
                }
                continue
            }

            out.append(chars[i])
            i += 1
        }

        return out
    }

    private static func parseReferenceLinkDefinition(_ line: String) -> (label: String, destination: String)? {
        guard let (_, remainder) = leadingASCIIPoolSpaces(line),
              remainder.first == "[" else {
            return nil
        }
        let chars = Array(remainder)
        guard let closeBracket = findMatchingBracket(in: chars, from: 0),
              closeBracket + 1 < chars.count,
              chars[closeBracket + 1] == ":" else {
            return nil
        }
        let label = String(chars[1..<closeBracket])
        guard !label.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }

        let afterColon = String(chars[(closeBracket + 2)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard let destination = extractLinkDestination(from: afterColon), !destination.isEmpty else {
            return nil
        }
        return (label, destination)
    }

    private static func normalizeReferenceLabel(_ label: String) -> String {
        label
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
    }

    private static func extractLinksFromLine(
        _ text: String,
        refDefinitions: [String: String]
    ) -> [String] {
        var hrefs: [String] = []
        let chars = Array(text)
        var i = 0

        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count {
                i += 2
                continue
            }

            // Skip image links `![alt](...)` or `![alt][ref]`
            if chars[i] == "!" && i + 1 < chars.count && chars[i + 1] == "[" {
                if let closeBracket = findMatchingBracket(in: chars, from: i + 1) {
                    if closeBracket + 1 < chars.count && chars[closeBracket + 1] == "(",
                       let closeParen = findMatchingParen(in: chars, from: closeBracket + 1) {
                        i = closeParen + 1
                        continue
                    }
                    if closeBracket + 1 < chars.count && chars[closeBracket + 1] == "[",
                       let closeRef = findMatchingBracket(in: chars, from: closeBracket + 1) {
                        i = closeRef + 1
                        continue
                    }
                }
                i += 2
                continue
            }

            if chars[i] == "[" {
                if let closeBracket = findMatchingBracket(in: chars, from: i) {
                    let linkText = String(chars[(i + 1)..<closeBracket])

                    // Inline link `[text](dest "title")`
                    if closeBracket + 1 < chars.count && chars[closeBracket + 1] == "(",
                       let closeParen = findMatchingParen(in: chars, from: closeBracket + 1) {
                        let rawInside = String(chars[(closeBracket + 2)..<closeParen])
                        if let dest = extractLinkDestination(from: rawInside), !dest.isEmpty {
                            hrefs.append(dest)
                        }
                        i = closeParen + 1
                        continue
                    }

                    // Full or collapsed reference link `[text][ref]` / `[text][]`
                    if closeBracket + 1 < chars.count && chars[closeBracket + 1] == "[",
                       let closeRef = findMatchingBracket(in: chars, from: closeBracket + 1) {
                        let refRaw = String(chars[(closeBracket + 2)..<closeRef])
                        let lookupKey = normalizeReferenceLabel(refRaw.isEmpty ? linkText : refRaw)
                        if let dest = refDefinitions[lookupKey] {
                            hrefs.append(dest)
                        }
                        i = closeRef + 1
                        continue
                    }

                    // Shortcut reference link `[label]`
                    if !refDefinitions.isEmpty {
                        let lookupKey = normalizeReferenceLabel(linkText)
                        if let dest = refDefinitions[lookupKey] {
                            hrefs.append(dest)
                            i = closeBracket + 1
                            continue
                        }
                    }
                }
            }

            // Inline HTML `<a href="...">` inside Markdown
            if chars[i] == "<",
               i + 2 < chars.count,
               chars[i + 1] == "a" || chars[i + 1] == "A",
               chars[i + 2].isWhitespace {
                let slice = String(chars[i...])
                if let (href, consumedChars) = extractHTMLAnchorHref(from: slice) {
                    hrefs.append(href)
                    i += max(1, consumedChars)
                    continue
                }
            }

            i += 1
        }

        return hrefs
    }

    private static func extractLinkDestination(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("<") {
            guard let closeAngle = trimmed.dropFirst().firstIndex(of: ">") else {
                return nil
            }
            let dest = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeAngle])
            return unescapeMarkdownPunctuation(dest).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Destination ends at first whitespace (optional title follows).
        var endIdx = trimmed.startIndex
        var parenDepth = 0
        var escaped = false
        while endIdx < trimmed.endIndex {
            let ch = trimmed[endIdx]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                if parenDepth == 0 { break }
                parenDepth -= 1
            } else if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                break
            }
            endIdx = trimmed.index(after: endIdx)
        }

        let dest = String(trimmed[..<endIdx])
        return dest.isEmpty ? nil : unescapeMarkdownPunctuation(dest)
    }

    private static func extractHTMLAnchorHref(from slice: String) -> (href: String, consumed: Int)? {
        let extracted = MCPHTMLTextExtractor.extractLinks(from: slice)
        guard let closeIdx = slice.firstIndex(of: ">") else { return nil }
        let consumed = slice.distance(from: slice.startIndex, to: slice.index(after: closeIdx))
        guard let first = extracted.first else { return nil }
        return (first.rawHref, consumed)
    }

    private static func findMatchingBracket(in chars: [Character], from openIndex: Int) -> Int? {
        var depth = 0
        var i = openIndex
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count {
                i += 2
                continue
            }
            if chars[i] == "[" {
                depth += 1
            } else if chars[i] == "]" {
                depth -= 1
                if depth == 0 {
                    return i
                }
            }
            i += 1
        }
        return nil
    }

    private static func findMatchingParen(in chars: [Character], from openIndex: Int) -> Int? {
        var depth = 0
        var inAngle = false
        var quoteChar: Character?
        var i = openIndex

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" && i + 1 < chars.count {
                i += 2
                continue
            }
            if let q = quoteChar {
                if ch == q {
                    quoteChar = nil
                }
                i += 1
                continue
            }
            if inAngle {
                if ch == ">" {
                    inAngle = false
                }
                i += 1
                continue
            }
            if ch == "<" && depth == 1 {
                inAngle = true
            } else if (ch == "\"" || ch == "'") && depth == 1 {
                quoteChar = ch
            } else if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    return i
                }
            }
            i += 1
        }
        return nil
    }

    private static func makeContextSnippet(from lineText: String) -> String {
        let trimmed = lineText.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(160))
    }
}
