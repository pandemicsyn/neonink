import Foundation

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

        var headings: [RawHeading] = []
        var activeFenceChar: Character?
        var activeFenceLength = 0
        var inHTMLCommentBlock = false
        var paragraphLines: [UTF8Line] = []

        var idx = startIndex
        while idx < lines.count {
            let line = lines[idx]
            idx += 1

            // 1. Active fenced code block
            if let fenceChar = activeFenceChar {
                if isFenceClosing(line.text, activeChar: fenceChar, activeLength: activeFenceLength) {
                    activeFenceChar = nil
                    activeFenceLength = 0
                }
                paragraphLines.removeAll(keepingCapacity: true)
                continue
            }

            // 2. Active multiline HTML comment block
            if inHTMLCommentBlock {
                if line.text.contains("-->") {
                    inHTMLCommentBlock = false
                }
                paragraphLines.removeAll(keepingCapacity: true)
                continue
            }

            // 3. Blank line resets paragraph accumulator
            if line.text.trimmingCharacters(in: .whitespaces).isEmpty {
                paragraphLines.removeAll(keepingCapacity: true)
                continue
            }

            // 4. Fenced code block opening (0-3 leading spaces)
            if let opening = parseFenceOpening(line.text) {
                activeFenceChar = opening.char
                activeFenceLength = opening.length
                paragraphLines.removeAll(keepingCapacity: true)
                continue
            }

            // 5. HTML comment block start (0-3 leading spaces + <!--)
            if startsHTMLCommentBlock(line.text) {
                if !closesHTMLCommentOnSameLine(line.text) {
                    inHTMLCommentBlock = true
                }
                paragraphLines.removeAll(keepingCapacity: true)
                continue
            }

            // 6. ATX heading (0-3 leading spaces, 1..6 '#', space/tab/EOL)
            if let atx = parseATXHeading(line.text) {
                headings.append(
                    RawHeading(
                        level: atx.level,
                        title: atx.title,
                        startByte: line.startByte,
                        startLine: line.lineNumber,
                        headingEndLine: line.lineNumber
                    )
                )
                paragraphLines.removeAll(keepingCapacity: true)
                continue
            }

            // 7. Setext heading underline (0-3 leading spaces, only '=' or '-' run + optional spaces/tabs)
            if !paragraphLines.isEmpty, let setextLevel = parseSetextUnderline(line.text) {
                let firstParaLine = paragraphLines[0]
                let combinedRaw = paragraphLines
                    .map { $0.text.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: " ")
                let title = cleanHeadingTitle(combinedRaw)
                headings.append(
                    RawHeading(
                        level: setextLevel,
                        title: title,
                        startByte: firstParaLine.startByte,
                        startLine: firstParaLine.lineNumber,
                        headingEndLine: line.lineNumber
                    )
                )
                paragraphLines.removeAll(keepingCapacity: true)
                continue
            }

            // 8. Non-paragraph block starters reset paragraph accumulator so they never become Setext headings.
            if isIndentedCodeLine(line.text)
                || isThematicBreak(line.text)
                || isBlockquoteOrListStarter(line.text)
                || parseReferenceLinkDefinition(line.text) != nil {
                paragraphLines.removeAll(keepingCapacity: true)
                continue
            }

            paragraphLines.append(line)
        }

        return headings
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
        for idx in 1..<lines.count {
            let trimmed = lines[idx].text.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if trimmed == "---" || trimmed == "..." {
                return hasMappingLine ? idx : nil
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            if lines[idx].text.hasPrefix(" ") || lines[idx].text.hasPrefix("\t") || trimmed.hasPrefix("- ") || trimmed == "-" {
                continue
            }
            if isYAMLKeyLine(trimmed) {
                hasMappingLine = true
                continue
            }
            // Non-YAML line encountered before closing delimiter: treat initial `---` as a thematic break.
            return nil
        }
        return nil
    }

    private static func isYAMLKeyLine(_ trimmed: String) -> Bool {
        guard let colonIdx = trimmed.firstIndex(of: ":"), colonIdx > trimmed.startIndex else {
            return false
        }
        let key = trimmed[..<colonIdx]
        guard let first = key.unicodeScalars.first,
              CharacterSet.letters.contains(first) || first == "_" else {
            return false
        }
        for scalar in key.unicodeScalars {
            if !(CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-") {
                return false
            }
        }
        let afterColon = trimmed.index(after: colonIdx)
        return afterColon == trimmed.endIndex || trimmed[afterColon] == " " || trimmed[afterColon] == "\t"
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

    private static func parseATXHeading(_ text: String) -> (level: Int, title: String)? {
        guard let (_, remainder) = leadingASCIIPoolSpaces(text) else { return nil }
        let hashCount = remainder.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashCount) else { return nil }

        let afterHashes = remainder.dropFirst(hashCount)
        if let firstAfter = afterHashes.first, firstAfter != " " && firstAfter != "\t" {
            return nil
        }

        let trimmed = stripATXClosingHashes(String(afterHashes).trimmingCharacters(in: CharacterSet(charactersIn: " \t")))
        return (hashCount, cleanHeadingTitle(trimmed))
    }

    private static func stripATXClosingHashes(_ text: String) -> String {
        guard text.hasSuffix("#") else { return text }
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev] == "#" {
                end = prev
            } else {
                break
            }
        }
        if end == text.startIndex {
            return ""
        }
        let before = text[text.index(before: end)]
        if before == " " || before == "\t" {
            return String(text[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        }
        return text
    }

    private static func parseSetextUnderline(_ text: String) -> Int? {
        guard let (_, remainder) = leadingASCIIPoolSpaces(text),
              let first = remainder.first,
              first == "=" || first == "-" else {
            return nil
        }
        let runLength = remainder.prefix(while: { $0 == first }).count
        guard runLength >= 1 else { return nil }
        let trailing = remainder.dropFirst(runLength)
        guard trailing.allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        return first == "=" ? 1 : 2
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

    private static func isBlockquoteOrListStarter(_ text: String) -> Bool {
        guard let (_, remainder) = leadingASCIIPoolSpaces(text),
              let first = remainder.first else {
            return false
        }
        if first == ">" {
            return true
        }
        if first == "-" || first == "*" || first == "+" {
            let after = remainder.dropFirst()
            return after.isEmpty || after.first == " " || after.first == "\t"
        }
        if first.isASCII && first.isNumber {
            let digits = remainder.prefix(while: { $0.isASCII && $0.isNumber })
            guard digits.count <= 9 else { return false }
            let afterDigits = remainder.dropFirst(digits.count)
            if let delim = afterDigits.first, delim == "." || delim == ")" {
                let afterDelim = afterDigits.dropFirst()
                return afterDelim.isEmpty || afterDelim.first == " " || afterDelim.first == "\t"
            }
        }
        return false
    }

    private static func cleanHeadingTitle(_ raw: String) -> String {
        guard !raw.isEmpty else { return "Untitled Heading" }
        var result = raw
        // Replace inline links/images `[label](dest)` / `![alt](dest)` -> `label`/`alt`
        result = stripInlineMarkdownLinks(result)
        // Strip backticks and simple emphasis wrappers while keeping Unicode intact
        result = result
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
        // Unescape common backslash escapes like `\#`, `\*`, `\_`
        result = unescapeMarkdownPunctuation(result)
        // Collapse internal whitespace
        let collapsed = result
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            .joined(separator: " ")
        return collapsed.isEmpty ? "Untitled Heading" : collapsed
    }

    private static func stripInlineMarkdownLinks(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            let isImage = chars[i] == "!" && i + 1 < chars.count && chars[i + 1] == "["
            let bracketStart = isImage ? i + 1 : i
            if chars[bracketStart] == "[" {
                if let closeBracket = findMatchingBracket(in: chars, from: bracketStart),
                   closeBracket + 1 < chars.count,
                   chars[closeBracket + 1] == "(",
                   let closeParen = findMatchingParen(in: chars, from: closeBracket + 1) {
                    let label = String(chars[(bracketStart + 1)..<closeBracket])
                    out.append(label)
                    i = closeParen + 1
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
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
