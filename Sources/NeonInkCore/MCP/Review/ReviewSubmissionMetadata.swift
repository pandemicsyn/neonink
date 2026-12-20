import Foundation

/// Safe, canonicalized reference to an agent session associated with a review submission.
///
/// Only canonical Codex thread links (`codex://threads/<uuid>`) are accepted as openable URLs.
/// Claude Code sessions (`provider` `"claude-code"` or `"claude"` with a valid UUID) expose a
/// copy-only `claude --resume <uuid>` command via `claudeResumeCommand`. Other providers' safe
/// machine identifiers remain copy-only with no arbitrary URLs or shell commands permitted.
public struct ReviewSessionReference: Codable, Equatable, Hashable, Sendable {
    static let maxProviderUTF8Bytes = 64
    static let maxIDUTF8Bytes = 256
    static let maxURLUTF8Bytes = 512

    private static let codexProvider = "codex"
    private static let claudeProviders: Set<String> = ["claude-code", "claude"]
    private static let codexThreadURLPrefix = "codex://threads/"

    public let provider: String?
    public let id: String?
    public let url: String?

    public var isEmpty: Bool {
        provider == nil && id == nil && url == nil
    }

    /// Safe canonical Codex desktop URL (`codex://threads/<uuid>`) eligible for opening in UI.
    public var codexURL: URL? {
        guard provider == Self.codexProvider,
              let id,
              let canonicalUUID = Self.canonicalUUID(from: id),
              url == Self.codexThreadURLString(forCanonicalUUID: canonicalUUID) else {
            return nil
        }
        return URL(string: Self.codexThreadURLString(forCanonicalUUID: canonicalUUID))
    }

    /// Safe copy-only Claude Code resume command (`claude --resume <uuid>`) for UI display/copy.
    public var claudeResumeCommand: String? {
        guard let provider,
              Self.claudeProviders.contains(provider),
              let id,
              let canonicalUUID = Self.canonicalUUID(from: id) else {
            return nil
        }
        return "claude --resume \(canonicalUUID)"
    }

    public init(
        provider: String? = nil,
        id: String? = nil,
        url: String? = nil
    ) {
        let providerInput = Self.parseProviderInput(provider)
        let idInput = Self.parseIDInput(id)
        let urlInput = Self.parseURLInput(url)

        switch urlInput {
        case .validCodex(let urlUUID, let canonicalURL):
            // Canonical Codex link must agree with any supplied provider and ID.
            switch providerInput {
            case .absent:
                break
            case .valid(let parsedProvider) where parsedProvider == Self.codexProvider:
                break
            case .valid, .invalid:
                self.provider = nil
                self.id = nil
                self.url = nil
                return
            }

            switch idInput {
            case .absent:
                break
            case .uuid(let parsedUUID) where parsedUUID == urlUUID:
                break
            case .uuid, .opaque, .invalid:
                self.provider = nil
                self.id = nil
                self.url = nil
                return
            }

            self.provider = Self.codexProvider
            self.id = urlUUID
            self.url = canonicalURL

        case .invalid:
            // Never retain an arbitrary or malformed URL. For Codex, reject the mismatched/tampered
            // session completely so we never synthesize an openable URL over a rejected URL and
            // remain Codable round-trip invariant.
            if case .valid(let parsedProvider) = providerInput, parsedProvider == Self.codexProvider {
                self.provider = nil
                self.id = nil
                self.url = nil
                return
            }
            self.provider = providerInput.validValue
            self.id = idInput.validValue
            self.url = nil

        case .absent:
            let resolvedProvider = providerInput.validValue
            let resolvedID = idInput.validValue
            if resolvedProvider == Self.codexProvider, case .uuid(let uuid) = idInput {
                self.provider = Self.codexProvider
                self.id = uuid
                self.url = Self.codexThreadURLString(forCanonicalUUID: uuid)
            } else {
                self.provider = resolvedProvider
                self.id = resolvedID
                self.url = nil
            }
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawProvider = try container.decodeIfPresent(String.self, forKey: .provider)
        let rawID = try container.decodeIfPresent(String.self, forKey: .id)
        let rawURL = try container.decodeIfPresent(String.self, forKey: .url)
        self.init(provider: rawProvider, id: rawID, url: rawURL)
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case id
        case url
    }

    // MARK: - Merge Helper (Queue & Store Enrichment)

    /// Merges an incoming session reference into an existing one without downgrading populated
    /// identity, stripping an existing provider on same-ID follow-ups, or cross-associating
    /// unrelated IDs and providers.
    ///
    /// - When `preserveExisting` is `false`: compatible provider-first + ID-only (and vice versa)
    ///   combine canonically; same-ID follow-ups without a provider preserve the existing provider
    ///   and derived URL/command; a new full session or provider reassignment replaces cleanly;
    ///   a different ID without a provider replaces without inheriting the prior provider.
    /// - When `preserveExisting` is `true` (e.g., late automatic after explicit): existing fields
    ///   are never overwritten (including provider-only explicit sessions); only compatible missing
    ///   provider or ID context is filled.
    static func merge(
        existing: ReviewSessionReference?,
        incoming: ReviewSessionReference?,
        preserveExisting: Bool = false
    ) -> ReviewSessionReference? {
        let normalizedExisting = existing.flatMap { $0.isEmpty ? nil : $0 }
        let normalizedIncoming = incoming.flatMap { $0.isEmpty ? nil : $0 }

        guard let incoming = normalizedIncoming else {
            return normalizedExisting
        }
        guard let existing = normalizedExisting else {
            return incoming
        }
        if incoming == existing {
            return existing
        }

        if preserveExisting {
            if let existingID = existing.id {
                if existing.provider == nil,
                   let incomingProvider = incoming.provider,
                   incoming.id == nil || incoming.id == existingID {
                    return combine(provider: incomingProvider, id: existingID) ?? existing
                }
                return existing
            }

            if let incomingID = incoming.id,
               incoming.provider == nil || incoming.provider == existing.provider {
                return combine(provider: existing.provider, id: incomingID) ?? existing
            }
            return existing
        }

        if let incomingID = incoming.id {
            if incoming.provider == nil,
               let existingProvider = existing.provider,
               existing.id == nil || existing.id == incomingID {
                return combine(provider: existingProvider, id: incomingID) ?? incoming
            }
            return incoming
        }

        // Provider-only incoming (`incoming.id == nil`, `incoming.provider != nil`).
        if let existingID = existing.id {
            if existing.provider == nil, let incomingProvider = incoming.provider {
                return combine(provider: incomingProvider, id: existingID) ?? existing
            }
            return existing
        }

        return incoming
    }

    private static func combine(provider: String?, id: String?) -> ReviewSessionReference? {
        let combined = ReviewSessionReference(provider: provider, id: id)
        return combined.isEmpty ? nil : combined
    }

    // MARK: - Strict Machine Identifier & URL Parsing

    private enum ProviderInput {
        case absent
        case valid(String)
        case invalid

        var validValue: String? {
            if case .valid(let value) = self { return value }
            return nil
        }
    }

    private enum IDInput {
        case absent
        case uuid(String)
        case opaque(String)
        case invalid

        var validValue: String? {
            switch self {
            case .uuid(let value), .opaque(let value):
                return value
            case .absent, .invalid:
                return nil
            }
        }
    }

    private enum URLInput {
        case absent
        case validCodex(uuid: String, canonicalURL: String)
        case invalid
    }

    private static func trimOuterASCIIWhitespace(_ raw: String?) -> String? {
        guard let raw else { return nil }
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

    private static func parseProviderInput(_ raw: String?) -> ProviderInput {
        guard let trimmed = trimOuterASCIIWhitespace(raw) else {
            return .absent
        }
        guard trimmed.utf8.count <= maxProviderUTF8Bytes,
              isSafeMachineSlug(trimmed) else {
            return .invalid
        }
        return .valid(trimmed.lowercased())
    }

    private static func parseIDInput(_ raw: String?) -> IDInput {
        guard let trimmed = trimOuterASCIIWhitespace(raw) else {
            return .absent
        }
        guard trimmed.utf8.count <= maxIDUTF8Bytes else {
            return .invalid
        }
        if let uuid = canonicalUUID(from: trimmed) {
            return .uuid(uuid)
        }
        if isSafeMachineSlug(trimmed) {
            return .opaque(trimmed)
        }
        return .invalid
    }

    private static func parseURLInput(_ raw: String?) -> URLInput {
        guard let trimmed = trimOuterASCIIWhitespace(raw) else {
            return .absent
        }
        guard trimmed.utf8.count <= maxURLUTF8Bytes,
              let uuid = parseCanonicalCodexThreadURL(trimmed) else {
            return .invalid
        }
        return .validCodex(uuid: uuid, canonicalURL: codexThreadURLString(forCanonicalUUID: uuid))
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

    private static func codexThreadURLString(forCanonicalUUID uuid: String) -> String {
        "\(codexThreadURLPrefix)\(uuid)"
    }

    private static func parseCanonicalCodexThreadURL(_ value: String) -> String? {
        guard value.utf8.count <= maxURLUTF8Bytes,
              value.hasPrefix(codexThreadURLPrefix) else {
            return nil
        }
        let remainder = String(value.dropFirst(codexThreadURLPrefix.count))
        guard let canonicalUUID = canonicalUUID(from: remainder) else {
            return nil
        }
        let canonicalString = codexThreadURLString(forCanonicalUUID: canonicalUUID)
        guard let components = URLComponents(string: canonicalString),
              components.scheme == Self.codexProvider,
              components.host == "threads",
              components.path == "/\(canonicalUUID)",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              URL(string: canonicalString) != nil else {
            return nil
        }
        return canonicalUUID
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
        self.session = session.flatMap { $0.isEmpty ? nil : $0 }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawTitle = try container.decodeIfPresent(String.self, forKey: .title)
        let rawMessage = try container.decodeIfPresent(String.self, forKey: .message)
        let rawAgent = try container.decodeIfPresent(String.self, forKey: .agent)
        let rawSession = try container.decodeIfPresent(ReviewSessionReference.self, forKey: .session)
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

        let merged = ReviewSubmissionMetadata(
            title: preserveExisting
                ? (normalizedExisting.title ?? normalizedIncoming.title)
                : (normalizedIncoming.title ?? normalizedExisting.title),
            message: preserveExisting
                ? (normalizedExisting.message ?? normalizedIncoming.message)
                : (normalizedIncoming.message ?? normalizedExisting.message),
            agent: preserveExisting
                ? (normalizedExisting.agent ?? normalizedIncoming.agent)
                : (normalizedIncoming.agent ?? normalizedExisting.agent),
            session: ReviewSessionReference.merge(
                existing: normalizedExisting.session,
                incoming: normalizedIncoming.session,
                preserveExisting: preserveExisting
            )
        )
        return merged.isEmpty ? nil : merged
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
