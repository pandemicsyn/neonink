import Foundation

/// Line-ending convention detected in or written to a UTF-8 source document.
public enum SourceLineEnding: String, Codable, Equatable, Hashable, Sendable {
    case lf
    case crlf
    case cr

    public var string: String {
        switch self {
        case .lf: return "\n"
        case .crlf: return "\r\n"
        case .cr: return "\r"
        }
    }

    public var utf8Bytes: [UInt8] {
        switch self {
        case .lf: return [0x0A]
        case .crlf: return [0x0D, 0x0A]
        case .cr: return [0x0D]
        }
    }
}

/// Source byte-format profile captured during strict UTF-8 decoding.
public struct SourceEncodingProfile: Codable, Equatable, Hashable, Sendable {
    /// Whether the source bytes began with the 3-byte UTF-8 BOM (`EF BB BF`).
    public let hasUTF8BOM: Bool
    /// Dominant line-ending convention used for newly inserted lines (defaults to `.lf` when none exist).
    public let preferredLineEnding: SourceLineEnding
    /// True when the source contained more than one line-ending style (`\n`, `\r\n`, `\r`).
    public let hasMixedLineEndings: Bool
    /// Whether the source ended with a line break (`\n`, `\r\n`, or `\r`).
    public let hasTrailingNewline: Bool
    /// The exact trailing line ending if `hasTrailingNewline` is true; otherwise `nil`.
    public let trailingLineEnding: SourceLineEnding?
    /// Observed counts of each line-ending style in the base document.
    public let lfCount: Int
    public let crlfCount: Int
    public let crCount: Int

    public static let defaultUTF8LF = SourceEncodingProfile()

    public init(
        hasUTF8BOM: Bool = false,
        preferredLineEnding: SourceLineEnding = .lf,
        hasTrailingNewline: Bool = false,
        trailingLineEnding: SourceLineEnding? = nil,
        lfCount: Int = 0,
        crlfCount: Int = 0,
        crCount: Int = 0
    ) {
        let safeLF = max(0, lfCount)
        let safeCRLF = max(0, crlfCount)
        let safeCR = max(0, crCount)
        let distinctStyles = (safeLF > 0 ? 1 : 0) + (safeCRLF > 0 ? 1 : 0) + (safeCR > 0 ? 1 : 0)
        self.hasUTF8BOM = hasUTF8BOM
        self.preferredLineEnding = preferredLineEnding
        self.hasMixedLineEndings = distinctStyles > 1
        self.hasTrailingNewline = hasTrailingNewline || trailingLineEnding != nil
        self.trailingLineEnding = trailingLineEnding ?? (hasTrailingNewline ? preferredLineEnding : nil)
        self.lfCount = safeLF
        self.crlfCount = safeCRLF
        self.crCount = safeCR
    }

    private enum CodingKeys: String, CodingKey {
        case hasUTF8BOM
        case preferredLineEnding
        case hasMixedLineEndings
        case hasTrailingNewline
        case trailingLineEnding
        case lfCount
        case crlfCount
        case crCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedHasUTF8BOM = try container.decode(Bool.self, forKey: .hasUTF8BOM)
        let decodedPreferred = try container.decode(SourceLineEnding.self, forKey: .preferredLineEnding)
        let decodedHasMixed = try container.decodeIfPresent(Bool.self, forKey: .hasMixedLineEndings)
        let decodedHasTrailing = try container.decodeIfPresent(Bool.self, forKey: .hasTrailingNewline)
        let decodedTrailing = try container.decodeIfPresent(SourceLineEnding.self, forKey: .trailingLineEnding)
        let decodedLF = try container.decodeIfPresent(Int.self, forKey: .lfCount)
        let decodedCRLF = try container.decodeIfPresent(Int.self, forKey: .crlfCount)
        let decodedCR = try container.decodeIfPresent(Int.self, forKey: .crCount)

        if let decodedLF, decodedLF < 0 {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "SourceEncodingProfile lfCount must be non-negative."
                )
            )
        }
        if let decodedCRLF, decodedCRLF < 0 {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "SourceEncodingProfile crlfCount must be non-negative."
                )
            )
        }
        if let decodedCR, decodedCR < 0 {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "SourceEncodingProfile crCount must be non-negative."
                )
            )
        }

        let hasAnyCountField = decodedLF != nil || decodedCRLF != nil || decodedCR != nil
        let safeLF = decodedLF ?? 0
        let safeCRLF = decodedCRLF ?? 0
        let safeCR = decodedCR ?? 0
        let distinctStyles = (safeLF > 0 ? 1 : 0) + (safeCRLF > 0 ? 1 : 0) + (safeCR > 0 ? 1 : 0)

        self.hasUTF8BOM = decodedHasUTF8BOM
        self.preferredLineEnding = decodedPreferred
        self.hasMixedLineEndings = hasAnyCountField ? (distinctStyles > 1) : (decodedHasMixed ?? false)
        let resolvedHasTrailing = (decodedHasTrailing ?? false) || decodedTrailing != nil
        self.hasTrailingNewline = resolvedHasTrailing
        self.trailingLineEnding = decodedTrailing ?? (resolvedHasTrailing ? decodedPreferred : nil)
        self.lfCount = safeLF
        self.crlfCount = safeCRLF
        self.crCount = safeCR
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hasUTF8BOM, forKey: .hasUTF8BOM)
        try container.encode(preferredLineEnding, forKey: .preferredLineEnding)
        try container.encode(hasMixedLineEndings, forKey: .hasMixedLineEndings)
        try container.encode(hasTrailingNewline, forKey: .hasTrailingNewline)
        try container.encodeIfPresent(trailingLineEnding, forKey: .trailingLineEnding)
        if lfCount > 0 || crlfCount > 0 || crCount > 0 {
            try container.encode(lfCount, forKey: .lfCount)
            try container.encode(crlfCount, forKey: .crlfCount)
            try container.encode(crCount, forKey: .crCount)
        }
    }
}

/// Strict, non-lossy UTF-8 source codec that normalizes line endings to LF for editing
/// and preserves untouched bytes (UTF-8 BOM, mixed or uniform line endings, trailing spaces,
/// decomposed Unicode, absence of trailing newline, frontmatter, and code blocks) on encode.
public enum SourceTextCodec {
    public static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// Bounded Myers edit budget passed to `DocumentDiffEngine.computeEditOperations` so encoding
    /// never exhibits quadratic or unbounded time/memory on huge edits.
    private static let defaultDiffEditBudget: Int = 2_000
    private static let largeFileLineThreshold: Int = 50_000
    private static let largeFileDiffEditBudget: Int = 1_024

    private struct RawLine {
        let content: Data
        let endingBytes: Data
        let ending: SourceLineEnding?
    }

    private struct EditedLine {
        let content: Data
        let hasLineBreak: Bool
    }

    /// Strictly decodes UTF-8 bytes into LF-normalized editor text and a `SourceEncodingProfile`.
    /// Returns `nil` for invalid UTF-8 (never performs lossy `U+FFFD` replacement).
    /// Strips a single leading UTF-8 BOM from `editorText` while recording `profile.hasUTF8BOM = true`.
    public static func decode(_ data: Data) -> (editorText: String, profile: SourceEncodingProfile)? {
        let hasBOM = startsWithUTF8BOM(data)
        let bodyStart = hasBOM ? data.index(data.startIndex, offsetBy: 3) : data.startIndex
        let body = data[bodyStart..<data.endIndex]

        if body.isEmpty {
            let profile = SourceEncodingProfile(
                hasUTF8BOM: hasBOM,
                preferredLineEnding: .lf,
                hasTrailingNewline: false,
                trailingLineEnding: nil,
                lfCount: 0,
                crlfCount: 0,
                crCount: 0
            )
            return (editorText: "", profile: profile)
        }

        var lfCount = 0
        var crlfCount = 0
        var crCount = 0
        var trailingEnding: SourceLineEnding?
        var normalizedBytes: [UInt8] = []
        normalizedBytes.reserveCapacity(body.count)

        body.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var i = 0
            while i < count {
                let b = bytes[i]
                if b == 0x0D {
                    if i + 1 < count && bytes[i + 1] == 0x0A {
                        crlfCount += 1
                        normalizedBytes.append(0x0A)
                        i += 2
                        if i == count {
                            trailingEnding = .crlf
                        }
                    } else {
                        crCount += 1
                        normalizedBytes.append(0x0A)
                        i += 1
                        if i == count {
                            trailingEnding = .cr
                        }
                    }
                } else if b == 0x0A {
                    lfCount += 1
                    normalizedBytes.append(0x0A)
                    i += 1
                    if i == count {
                        trailingEnding = .lf
                    }
                } else {
                    normalizedBytes.append(b)
                    i += 1
                }
            }
        }

        guard let editorText = String(validating: normalizedBytes, as: UTF8.self) else {
            return nil
        }

        let preferred = dominantLineEnding(lfCount: lfCount, crlfCount: crlfCount, crCount: crCount)

        let profile = SourceEncodingProfile(
            hasUTF8BOM: hasBOM,
            preferredLineEnding: preferred,
            hasTrailingNewline: trailingEnding != nil,
            trailingLineEnding: trailingEnding,
            lfCount: lfCount,
            crlfCount: crlfCount,
            crCount: crCount
        )
        return (editorText: editorText, profile: profile)
    }

    /// Encodes `editedText` back to raw UTF-8 bytes using `baseRawData` and `profile` so that
    /// unchanged lines keep their exact original bytes and line endings, and no-op edits return
    /// `baseRawData` byte-for-byte. Uses exact UTF-8 byte comparisons rather than Unicode canonical equality.
    public static func encode(
        editedText: String,
        baseEditorText: String,
        baseRawData: Data,
        profile: SourceEncodingProfile
    ) -> Data {
        let baseHasBOM = startsWithUTF8BOM(baseRawData)
        let baseMatchesNormalized = rawDataMatchesNormalizedText(
            baseRawData,
            hasBOM: baseHasBOM,
            normalizedText: baseEditorText
        )

        // Exact byte-for-byte no-op fast path (no Unicode canonicalization).
        if baseMatchesNormalized,
           baseHasBOM == profile.hasUTF8BOM,
           utf8BytesEqual(editedText, baseEditorText) {
            return baseRawData
        }

        let editedData = Data(editedText.utf8)
        let editedLines = splitEditedLines(editedData)

        // Fallback when baseRawData does not correspond to baseEditorText: encode directly with profile.
        guard baseMatchesNormalized else {
            return encodeDirectly(editedLines: editedLines, profile: profile)
        }

        let baseBodyStart = baseHasBOM ? baseRawData.index(baseRawData.startIndex, offsetBy: 3) : baseRawData.startIndex
        let baseBody = baseRawData[baseBodyStart..<baseRawData.endIndex]
        let baseLines = splitRawLines(baseBody)

        if editedLines.isEmpty {
            return profile.hasUTF8BOM ? Data(utf8BOM) : Data()
        }

        if baseLines.isEmpty {
            return encodeDirectly(editedLines: editedLines, profile: profile)
        }

        let (priorIDs, currentIDs) = internLineBytes(baseLines: baseLines, editedLines: editedLines)
        let maxLines = max(priorIDs.count, currentIDs.count)
        let editBudget = maxLines > largeFileLineThreshold ? largeFileDiffEditBudget : defaultDiffEditBudget
        let (ops, _) = DocumentDiffEngine.computeEditOperations(
            priorIDs: priorIDs,
            currentIDs: currentIDs,
            maxEditBudget: editBudget
        )

        let preferredBytes = profile.preferredLineEnding.utf8Bytes
        var output = Data()
        let estimatedEndingGrowth = profile.preferredLineEnding == .crlf ? editedLines.count : 0
        output.reserveCapacity((profile.hasUTF8BOM ? 3 : 0) + editedData.count + estimatedEndingGrowth)

        if profile.hasUTF8BOM {
            output.append(contentsOf: utf8BOM)
        }

        var deletedInHunk: [Int] = []
        var insertedInHunk: [Int] = []

        func flushHunk() {
            guard !insertedInHunk.isEmpty else {
                deletedInHunk.removeAll(keepingCapacity: true)
                return
            }
            for (offset, editedIndex) in insertedInHunk.enumerated() {
                let editedLine = editedLines[editedIndex]
                output.append(editedLine.content)
                if editedLine.hasLineBreak {
                    if offset < deletedInHunk.count,
                       let replacedEnding = baseLines[deletedInHunk[offset]].ending {
                        output.append(contentsOf: replacedEnding.utf8Bytes)
                    } else {
                        output.append(contentsOf: preferredBytes)
                    }
                }
            }
            deletedInHunk.removeAll(keepingCapacity: true)
            insertedInHunk.removeAll(keepingCapacity: true)
        }

        for op in ops {
            switch op {
            case .equal(let priorIndex, let editedIndex):
                flushHunk()
                let baseLine = baseLines[priorIndex]
                let editedLine = editedLines[editedIndex]
                output.append(baseLine.content)
                if editedLine.hasLineBreak {
                    if !baseLine.endingBytes.isEmpty {
                        output.append(baseLine.endingBytes)
                    } else {
                        output.append(contentsOf: preferredBytes)
                    }
                }
            case .delete(let priorIndex):
                deletedInHunk.append(priorIndex)
            case .insert(let editedIndex):
                insertedInHunk.append(editedIndex)
            }
        }
        flushHunk()

        return output
    }

    /// Exact UTF-8 byte comparison between two strings (does NOT perform Unicode canonical equivalence).
    public static func utf8BytesEqual(_ lhs: String, _ rhs: String) -> Bool {
        guard lhs.utf8.count == rhs.utf8.count else { return false }
        if let equal = lhs.utf8.withContiguousStorageIfAvailable({ left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                guard let a = left.baseAddress, let b = right.baseAddress else { return left.isEmpty }
                return a == b || memcmp(a, b, left.count) == 0
            }
        }) ?? nil { return equal }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    // MARK: - Internal Helpers

    private static func startsWithUTF8BOM(_ data: Data) -> Bool {
        data.count >= 3 && data.prefix(3).elementsEqual(utf8BOM)
    }

    private static func dominantLineEnding(lfCount: Int, crlfCount: Int, crCount: Int) -> SourceLineEnding {
        if crlfCount == 0 && lfCount == 0 && crCount == 0 {
            return .lf
        }
        if crlfCount > lfCount && crlfCount >= crCount {
            return .crlf
        }
        if lfCount >= crCount {
            return .lf
        }
        return .cr
    }

    /// Verifies in O(N) with zero allocations that `rawData` (after optional BOM) normalizes
    /// to the exact UTF-8 bytes of `normalizedText`.
    private static func rawDataMatchesNormalizedText(
        _ rawData: Data,
        hasBOM: Bool,
        normalizedText: String
    ) -> Bool {
        let bodyStart = hasBOM ? rawData.index(rawData.startIndex, offsetBy: 3) : rawData.startIndex
        let body = rawData[bodyStart..<rawData.endIndex]
        let expectedUTF8 = normalizedText.utf8
        var expectedIterator = expectedUTF8.makeIterator()

        let matchedBody = body.withUnsafeBytes { raw -> Bool in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else {
                return raw.isEmpty
            }
            let count = raw.count
            var i = 0
            while i < count {
                let b = bytes[i]
                let normalizedByte: UInt8
                if b == 0x0D {
                    if i + 1 < count && bytes[i + 1] == 0x0A {
                        i += 2
                    } else {
                        i += 1
                    }
                    normalizedByte = 0x0A
                } else {
                    normalizedByte = b
                    i += 1
                }

                guard let expectedByte = expectedIterator.next(),
                      expectedByte == normalizedByte else {
                    return false
                }
            }
            return true
        }

        guard matchedBody else { return false }
        return expectedIterator.next() == nil
    }

    private static func splitRawLines(_ body: Data) -> [RawLine] {
        guard !body.isEmpty else { return [] }

        let baseStart = body.startIndex
        let count = body.count
        var lines: [RawLine] = []
        lines.reserveCapacity(max(16, count / 40))

        body.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var lineStart = 0
            var i = 0

            while i < count {
                let b = bytes[i]
                if b == 0x0D || b == 0x0A {
                    let contentEnd = i
                    let endingLength: Int
                    let endingStyle: SourceLineEnding
                    if b == 0x0D && i + 1 < count && bytes[i + 1] == 0x0A {
                        endingLength = 2
                        endingStyle = .crlf
                    } else if b == 0x0D {
                        endingLength = 1
                        endingStyle = .cr
                    } else {
                        endingLength = 1
                        endingStyle = .lf
                    }

                    let contentSlice = body[
                        body.index(baseStart, offsetBy: lineStart)..<body.index(baseStart, offsetBy: contentEnd)
                    ]
                    let endingSlice = body[
                        body.index(baseStart, offsetBy: contentEnd)..<body.index(baseStart, offsetBy: contentEnd + endingLength)
                    ]
                    lines.append(RawLine(content: contentSlice, endingBytes: endingSlice, ending: endingStyle))
                    i += endingLength
                    lineStart = i
                } else {
                    i += 1
                }
            }

            if lineStart < count {
                let contentSlice = body[
                    body.index(baseStart, offsetBy: lineStart)..<body.index(baseStart, offsetBy: count)
                ]
                lines.append(RawLine(content: contentSlice, endingBytes: Data(), ending: nil))
            }
        }

        return lines
    }

    private static func splitEditedLines(_ data: Data) -> [EditedLine] {
        guard !data.isEmpty else { return [] }

        let baseStart = data.startIndex
        let count = data.count
        var lines: [EditedLine] = []
        lines.reserveCapacity(max(16, count / 40))

        data.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var lineStart = 0
            var i = 0

            while i < count {
                let b = bytes[i]
                if b == 0x0D || b == 0x0A {
                    let contentEnd = i
                    let endingLength = (b == 0x0D && i + 1 < count && bytes[i + 1] == 0x0A) ? 2 : 1
                    let contentSlice = data[
                        data.index(baseStart, offsetBy: lineStart)..<data.index(baseStart, offsetBy: contentEnd)
                    ]
                    lines.append(EditedLine(content: contentSlice, hasLineBreak: true))
                    i += endingLength
                    lineStart = i
                } else {
                    i += 1
                }
            }

            if lineStart < count {
                let contentSlice = data[
                    data.index(baseStart, offsetBy: lineStart)..<data.index(baseStart, offsetBy: count)
                ]
                lines.append(EditedLine(content: contentSlice, hasLineBreak: false))
            }
        }

        return lines
    }

    /// Interns lines by exact raw UTF-8 byte sequence (`Data` equality/hashing, never `String` canonical equality).
    private static func internLineBytes(
        baseLines: [RawLine],
        editedLines: [EditedLine]
    ) -> (priorIDs: [Int], currentIDs: [Int]) {
        var table: [Data: Int] = [:]
        table.reserveCapacity(max(baseLines.count, editedLines.count))
        var nextID = 0

        var priorIDs: [Int] = []
        priorIDs.reserveCapacity(baseLines.count)
        for line in baseLines {
            if let existing = table[line.content] {
                priorIDs.append(existing)
            } else {
                table[line.content] = nextID
                priorIDs.append(nextID)
                nextID += 1
            }
        }

        var currentIDs: [Int] = []
        currentIDs.reserveCapacity(editedLines.count)
        for line in editedLines {
            if let existing = table[line.content] {
                currentIDs.append(existing)
            } else {
                table[line.content] = nextID
                currentIDs.append(nextID)
                nextID += 1
            }
        }

        return (priorIDs, currentIDs)
    }

    private static func encodeDirectly(
        editedLines: [EditedLine],
        profile: SourceEncodingProfile
    ) -> Data {
        let preferredBytes = profile.preferredLineEnding.utf8Bytes
        var output = Data()
        if profile.hasUTF8BOM {
            output.append(contentsOf: utf8BOM)
        }
        for line in editedLines {
            output.append(line.content)
            if line.hasLineBreak {
                output.append(contentsOf: preferredBytes)
            }
        }
        return output
    }
}
