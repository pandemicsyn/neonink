import Foundation

/// Safe, canonicalized reference to an agent session associated with a review submission.
public struct ReviewSessionReference: Codable, Equatable, Hashable, Sendable {
    static let maxProviderUTF8Bytes = 64
    static let maxIDUTF8Bytes = 256

    public let provider: String
    public let id: String

    public var codexURL: URL? {
        guard provider == "codex", Self.canonicalUUID(from: id) != nil else { return nil }
        return URL(string: "codex://threads/\(id)")
    }

    public var claudeResumeCommand: String? {
        guard provider == "claude-code" || provider == "claude",
              Self.canonicalUUID(from: id) != nil else { return nil }
        return "claude --resume \(id)"
    }

    public init?(provider: String, id: String) {
        guard let provider = Self.trimOuterASCIIWhitespace(provider),
              let id = Self.trimOuterASCIIWhitespace(id),
              provider.utf8.count <= Self.maxProviderUTF8Bytes,
              id.utf8.count <= Self.maxIDUTF8Bytes,
              Self.isSafeMachineSlug(provider), Self.isSafeMachineSlug(id) else { return nil }
        self.provider = provider.lowercased()
        self.id = Self.canonicalUUID(from: id) ?? id
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let session = try Self(
            provider: container.decode(String.self, forKey: .provider),
            id: container.decode(String.self, forKey: .id)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "Invalid review session.")
        }
        self = session
    }

    private static func trimOuterASCIIWhitespace(_ raw: String) -> String? {
        let scalars = raw.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex

        while start < end, isOuterTrimWhitespace(scalars[start]) {
            start = scalars.index(after: start)
        }
        while end > start {
            let previous = scalars.index(before: end)
            if isOuterTrimWhitespace(scalars[previous]) {
                end = previous
            } else {
                break
            }
        }

        guard start < end else { return nil }
        return String(scalars[start..<end])
    }

    private static func isOuterTrimWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x20, 0x09, 0x0A, 0x0D: // space, tab, LF, CR
            return true
        default:
            return false
        }
    }

    private static func isSafeMachineSlug(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard let first = bytes.first, isASCIIAlphanumeric(first) else {
            return false
        }
        for byte in bytes {
            if isASCIIAlphanumeric(byte) || byte == 45 || byte == 46 || byte == 95 { // '-', '.', '_'
                continue
            }
            return false
        }
        return true
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) // '0'...'9'
            || (byte >= 65 && byte <= 90) // 'A'...'Z'
            || (byte >= 97 && byte <= 122) // 'a'...'z'
    }

    private static func canonicalUUID(from value: String) -> String? {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else {
            return nil
        }
        var lowercased: [UInt8] = []
        lowercased.reserveCapacity(36)
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == 45 else { return nil } // '-'
                lowercased.append(45)
            } else if byte >= 48 && byte <= 57 { // '0'...'9'
                lowercased.append(byte)
            } else if byte >= 97 && byte <= 102 { // 'a'...'f'
                lowercased.append(byte)
            } else if byte >= 65 && byte <= 70 { // 'A'...'F'
                lowercased.append(byte + 32)
            } else {
                return nil
            }
        }
        return String(decoding: lowercased, as: UTF8.self)
    }
}

/// Optional, bounded, sanitized metadata submitted alongside a review request.
///
/// Every initializer and `Codable` decode trims outer whitespace, strips control and visual-spoofing
/// characters, enforces strict UTF-8 byte limits without truncating machine identifiers, and collapses
/// empty optionals to `nil`.
public struct ReviewSubmissionMetadata: Codable, Equatable, Hashable, Sendable {
    static let maxTitleUTF8Bytes = 160
    static let maxMessageUTF8Bytes = 1000
    static let maxAgentUTF8Bytes = 80

    public let title: String?
    public let message: String?
    public let agent: String?
    public let session: ReviewSessionReference?

    public var isEmpty: Bool {
        title == nil && message == nil && agent == nil && session == nil
    }

    public init(
        title: String? = nil,
        message: String? = nil,
        agent: String? = nil,
        session: ReviewSessionReference? = nil
    ) {
        self.title = Self.sanitizeText(
            title,
            maxUTF8Bytes: Self.maxTitleUTF8Bytes,
            allowNewlines: false
        )
        self.message = Self.sanitizeText(
            message,
            maxUTF8Bytes: Self.maxMessageUTF8Bytes,
            allowNewlines: true
        )
        self.agent = Self.sanitizeText(
            agent,
            maxUTF8Bytes: Self.maxAgentUTF8Bytes,
            allowNewlines: false
        )
        self.session = session
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawTitle = try container.decodeIfPresent(String.self, forKey: .title)
        let rawMessage = try container.decodeIfPresent(String.self, forKey: .message)
        let rawAgent = try container.decodeIfPresent(String.self, forKey: .agent)
        // Older pending requests and Inbox entries may contain only half a session.
        let rawSession = try? container.decode(ReviewSessionReference.self, forKey: .session)
        self.init(title: rawTitle, message: rawMessage, agent: rawAgent, session: rawSession)
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case message
        case agent
        case session
    }

    // MARK: - Merge Helper (Queue & Store Enrichment)

    /// Merges incoming metadata into existing metadata without replacing populated fields with `nil`.
    ///
    /// When `preserveExisting` is `true` (for example, when a late automatic submission arrives
    /// after an explicit `request_review`), populated fields in `existing` are preserved and only
    /// missing compatible context from `incoming` is filled.
    static func merge(
        existing: ReviewSubmissionMetadata?,
        incoming: ReviewSubmissionMetadata?,
        preserveExisting: Bool = false
    ) -> ReviewSubmissionMetadata? {
        let normalizedExisting = existing.flatMap { $0.isEmpty ? nil : $0 }
        let normalizedIncoming = incoming.flatMap { $0.isEmpty ? nil : $0 }

        guard let normalizedIncoming else {
            return normalizedExisting
        }
        guard let normalizedExisting else {
            return normalizedIncoming
        }

        let preferred = preserveExisting ? normalizedExisting : normalizedIncoming
        let fallback = preserveExisting ? normalizedIncoming : normalizedExisting
        return ReviewSubmissionMetadata(
            title: preferred.title ?? fallback.title,
            message: preferred.message ?? fallback.message,
            agent: preferred.agent ?? fallback.agent,
            session: preferred.session ?? fallback.session
        )
    }

    // MARK: - Text Sanitization & UTF-8 Bounding

    static func sanitizeText(
        _ raw: String?,
        maxUTF8Bytes: Int,
        allowNewlines: Bool
    ) -> String? {
        guard let raw, !raw.isEmpty else {
            return nil
        }

        var cleanedScalars = String.UnicodeScalarView()
        cleanedScalars.reserveCapacity(min(raw.unicodeScalars.count, maxUTF8Bytes))

        var previousWasCR = false
        for scalar in raw.unicodeScalars {
            if scalar.value == 0x0D { // CR
                cleanedScalars.append(allowNewlines ? "\n" : " ")
                previousWasCR = true
                continue
            }
            if scalar.value == 0x0A { // LF
                if previousWasCR {
                    previousWasCR = false
                    continue
                }
                cleanedScalars.append(allowNewlines ? "\n" : " ")
                continue
            }
            previousWasCR = false

            if scalar.value == 0x09 { // TAB
                cleanedScalars.append(" ")
                continue
            }

            if isDisallowedControlOrSpoofingScalar(scalar) {
                continue
            }

            cleanedScalars.append(scalar)
        }

        let trimmed = String(cleanedScalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let bounded: String
        if trimmed.utf8.count <= maxUTF8Bytes {
            bounded = trimmed
        } else {
            var prefix = ""
            prefix.reserveCapacity(maxUTF8Bytes)
            var byteCount = 0
            for character in trimmed {
                let charBytes = String(character).utf8.count
                if byteCount + charBytes > maxUTF8Bytes {
                    break
                }
                prefix.append(character)
                byteCount += charBytes
            }
            bounded = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return bounded.isEmpty ? nil : bounded
    }

    private static func isDisallowedControlOrSpoofingScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isNoncharacterCodePoint {
            return true
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator:
            return true
        default:
            break
        }
        switch scalar.value {
        case 0x034F, // COMBINING GRAPHEME JOINER
             0x115F, // HANGUL CHOSEONG FILLER
             0x1160, // HANGUL JUNGSEONG FILLER
             0x180E, // MONGOLIAN VOWEL SEPARATOR
             0x3164, // HANGUL FILLER
             0xFFA0: // HALFWIDTH HANGUL FILLER
            return true
        default:
            return false
        }
    }
}
