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
}
