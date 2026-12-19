import Foundation

enum LineEndingStyle: Equatable, Sendable {
    case lf
    case crlf
    case cr

    var bytes: [UInt8] {
        switch self {
        case .lf: return [0x0A]
        case .crlf: return [0x0D, 0x0A]
        case .cr: return [0x0D]
        }
    }
}

enum MCPWriteContentBuilder {
    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    static func detectLineEnding(in data: Data) -> LineEndingStyle? {
        var crlfCount = 0
        var lfCount = 0
        var crCount = 0

        data.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var i = 0
            while i < count {
                let b = bytes[i]
                if b == 0x0D {
                    if i + 1 < count && bytes[i + 1] == 0x0A {
                        crlfCount += 1
                        i += 2
                        continue
                    }
                    crCount += 1
                } else if b == 0x0A {
                    lfCount += 1
                }
                i += 1
            }
        }

        if crlfCount == 0 && lfCount == 0 && crCount == 0 {
            return nil
        }
        if crlfCount > 0 && lfCount == 0 && crCount == 0 {
            return .crlf
        }
        if lfCount > 0 && crlfCount == 0 && crCount == 0 {
            return .lf
        }
        if crCount > 0 && crlfCount == 0 && lfCount == 0 {
            return .cr
        }
        if crlfCount > lfCount && crlfCount >= crCount {
            return .crlf
        }
        if lfCount >= crCount {
            return .lf
        }
        return .cr
    }

    static func normalizeLineEndings(of utf8Bytes: Data, to style: LineEndingStyle) -> Data {
        let replacement = style.bytes
        var output = Data()
        output.reserveCapacity(utf8Bytes.count + 16)

        utf8Bytes.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var i = 0
            while i < count {
                let b = bytes[i]
                if b == 0x0D {
                    if i + 1 < count && bytes[i + 1] == 0x0A {
                        i += 2
                    } else {
                        i += 1
                    }
                    output.append(contentsOf: replacement)
                } else if b == 0x0A {
                    output.append(contentsOf: replacement)
                    i += 1
                } else {
                    output.append(b)
                    i += 1
                }
            }
        }

        return output
    }

    static func isValidUTF8Boundary(_ offset: Int, in data: Data) -> Bool {
        guard offset >= 0 && offset <= data.count else { return false }
        if offset == 0 || offset == data.count {
            return true
        }
        let byte = data[data.index(data.startIndex, offsetBy: offset)]
        // A byte is a UTF-8 codepoint start iff it is not a continuation byte (10xxxxxx).
        return (byte & 0xC0) != 0x80
    }

    static func splitsCRLF(_ offset: Int, in data: Data) -> Bool {
        guard offset > 0 && offset < data.count else { return false }
        let prev = data[data.index(data.startIndex, offsetBy: offset - 1)]
        let curr = data[data.index(data.startIndex, offsetBy: offset)]
        return prev == 0x0D && curr == 0x0A
    }

    static func endsWithLineBreak(_ data: Data) -> Bool {
        guard let last = data.last else { return false }
        return last == 0x0A || last == 0x0D
    }

    /// Replaces `sectionRange` inside `existingData` while preserving all prefix/suffix bytes verbatim
    /// and matching the document's line-ending convention inside the replaced section.
    static func buildMarkdownSectionReplacement(
        existingData: Data,
        sectionRange: Range<Int>,
        sectionID: String,
        replacementContent: String
    ) throws -> Data {
        guard sectionRange.lowerBound >= 0,
              sectionRange.upperBound <= existingData.count,
              sectionRange.lowerBound < sectionRange.upperBound,
              isValidUTF8Boundary(sectionRange.lowerBound, in: existingData),
              isValidUTF8Boundary(sectionRange.upperBound, in: existingData),
              !splitsCRLF(sectionRange.lowerBound, in: existingData),
              !splitsCRLF(sectionRange.upperBound, in: existingData) else {
            throw MCPWriteError.invalidSectionRange(sectionID: sectionID)
        }

        let startIndex = existingData.startIndex
        let lower = existingData.index(startIndex, offsetBy: sectionRange.lowerBound)
        let upper = existingData.index(startIndex, offsetBy: sectionRange.upperBound)

        let prefix = existingData[startIndex..<lower]
        let replacedSlice = existingData[lower..<upper]
        let suffix = existingData[upper..<existingData.endIndex]

        let targetStyle = detectLineEnding(in: Data(replacedSlice))
            ?? detectLineEnding(in: existingData)

        var replacementBytes = Data(replacementContent.utf8)
        if let targetStyle {
            replacementBytes = normalizeLineEndings(of: replacementBytes, to: targetStyle)
        }

        // Preserve trailing line break at section boundary when the replaced section ended with a
        // line break and the incoming replacement omitted one, so following sections never glue onto
        // the last line of the replacement and EOF newline conventions stay intact.
        if !replacementBytes.isEmpty,
           endsWithLineBreak(Data(replacedSlice)),
           !endsWithLineBreak(replacementBytes) {
            let lineEnding = targetStyle ?? .lf
            replacementBytes.append(contentsOf: lineEnding.bytes)
        }

        var result = Data()
        result.reserveCapacity(prefix.count + replacementBytes.count + suffix.count)
        result.append(prefix)
        result.append(replacementBytes)
        result.append(suffix)
        return result
    }

    /// Builds complete HTML replacement bytes while preserving the existing file's line ending
    /// convention and optional UTF-8 BOM.
    static func buildHTMLReplacement(
        existingData: Data,
        replacementContent: String
    ) -> Data {
        let targetStyle = detectLineEnding(in: existingData)
        var replacementBytes = Data(replacementContent.utf8)
        if let targetStyle {
            replacementBytes = normalizeLineEndings(of: replacementBytes, to: targetStyle)
        }

        let existingHasBOM = existingData.count >= 3 && existingData.prefix(3).elementsEqual(utf8BOM)
        let replacementHasBOM = replacementBytes.count >= 3 && replacementBytes.prefix(3).elementsEqual(utf8BOM)

        if existingHasBOM && !replacementHasBOM {
            var withBOM = Data(capacity: 3 + replacementBytes.count)
            withBOM.append(contentsOf: utf8BOM)
            withBOM.append(replacementBytes)
            return withBOM
        }

        return replacementBytes
    }

    /// Renders a bounded unified diff and statistics from raw prior/proposed bytes.
    static func buildDiff(
        priorData: Data?,
        newData: Data,
        relativePath: String,
        format: DocumentFormat,
        isCreate: Bool,
        maxDiffBytes: Int
    ) -> MCPWriteDiff {
        let priorBytesCount = priorData?.count ?? 0
        let newBytesCount = newData.count

        if let priorData, priorData == newData {
            return MCPWriteDiff(
                unifiedDiff: "",
                truncated: false,
                addedLines: 0,
                removedLines: 0,
                totalHunks: 0,
                hasChanges: false,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
        }

        let priorText = priorData.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let newText = String(decoding: newData, as: UTF8.self)

        let engineResult = DocumentDiffEngine.diff(
            prior: priorText,
            current: newText,
            format: format
        )

        let fromHeader = isCreate ? "--- /dev/null\n" : "--- a/\(relativePath)\n"
        let toHeader = "+++ b/\(relativePath)\n"

        if engineResult.summary.hasLineEndingOnlyChanges {
            let note = fromHeader + toHeader + "# Only line endings changed\n"
            let (bounded, wasTruncated) = truncateUTF8(note, maxBytes: maxDiffBytes)
            return MCPWriteDiff(
                unifiedDiff: bounded,
                truncated: wasTruncated,
                addedLines: 0,
                removedLines: 0,
                totalHunks: 0,
                hasChanges: true,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
        }

        if engineResult.isBoundedFallback {
            let summaryNote = fromHeader + toHeader + "# Diff preview truncated (document exceeds inline diff budget)\n"
            let (bounded, _) = truncateUTF8(summaryNote, maxBytes: maxDiffBytes)
            return MCPWriteDiff(
                unifiedDiff: bounded,
                truncated: true,
                addedLines: engineResult.summary.addedLines,
                removedLines: engineResult.summary.removedLines,
                totalHunks: engineResult.summary.totalHunks,
                hasChanges: true,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
        }

        if engineResult.hunks.isEmpty {
            // Bytes differed (e.g. BOM-only change) even though decoded lines matched.
            let note = fromHeader + toHeader + "# Document metadata or byte encoding changed\n"
            let (bounded, wasTruncated) = truncateUTF8(note, maxBytes: maxDiffBytes)
            return MCPWriteDiff(
                unifiedDiff: bounded,
                truncated: wasTruncated || engineResult.isTruncated,
                addedLines: engineResult.summary.addedLines,
                removedLines: engineResult.summary.removedLines,
                totalHunks: engineResult.summary.totalHunks,
                hasChanges: true,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
        }

        var output = ""
        var currentBytes = 0
        var truncated = engineResult.isTruncated

        func appendLine(_ line: String) -> Bool {
            let lineBytes = line.utf8.count
            if currentBytes + lineBytes > maxDiffBytes {
                truncated = true
                return false
            }
            output.append(line)
            currentBytes += lineBytes
            return true
        }

        if appendLine(fromHeader), appendLine(toHeader) {
            hunkLoop: for hunk in engineResult.hunks {
                let hunkHeader = "\(hunk.headerRangeLabel)\n"
                guard appendLine(hunkHeader) else { break hunkLoop }
                for line in hunk.lines {
                    let prefix: String
                    switch line.kind {
                    case .context: prefix = " "
                    case .removed: prefix = "-"
                    case .added: prefix = "+"
                    }
                    let rendered = "\(prefix)\(line.displayText)\n"
                    guard appendLine(rendered) else { break hunkLoop }
                }
            }
        }

        return MCPWriteDiff(
            unifiedDiff: output,
            truncated: truncated,
            addedLines: engineResult.summary.addedLines,
            removedLines: engineResult.summary.removedLines,
            totalHunks: engineResult.summary.totalHunks,
            hasChanges: true,
            priorBytes: priorBytesCount,
            newBytes: newBytesCount
        )
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> (String, Bool) {
        if text.utf8.count <= maxBytes {
            return (text, false)
        }
        var result = ""
        var used = 0
        for scalar in text.unicodeScalars {
            let scalarLen = scalar.utf8.count
            if used + scalarLen > maxBytes {
                break
            }
            result.unicodeScalars.append(scalar)
            used += scalarLen
        }
        return (result, true)
    }
}
