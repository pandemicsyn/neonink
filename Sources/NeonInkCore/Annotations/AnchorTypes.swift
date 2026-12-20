import Foundation

/// Identifies the visible text surface from which a `TextQuoteAnchor` was captured.
public enum AnchorSurfaceKind: String, Codable, Hashable, Sendable {
    case renderedMarkdown
    case markdownSource
    case htmlVisibleText
}

/// Result of resolving an immutable `TextQuoteAnchor` against a document revision's visible text.
public enum AnchorResolution: Hashable, Sendable {
    case attached(NSRange)
    case ambiguous([NSRange])
    case missing
}

/// An immutable W3C-style text-quote anchor bound to exact UTF-16 code-unit boundaries.
public struct TextQuoteAnchor: Codable, Hashable, Sendable {
    /// Maximum UTF-16 document length accepted for capture and resolution (2 MiB of UTF-16 code units).
    public static let maxDocumentUTF16Length = 2 * 1024 * 1024
    /// Maximum UTF-16 quote length accepted for capture and resolution.
    public static let maxQuoteUTF16Length = 16 * 1024
    /// Default UTF-16 window captured on each side of the quote for contextual disambiguation.
    public static let defaultContextUTF16Length = 64
    /// Maximum UTF-16 context length accepted on each side when validating an anchor.
    public static let maxContextUTF16Length = 512
    /// Maximum UTF-16 length accepted for a revision identifier.
    public static let maxRevisionUTF16Length = 512
    /// Maximum number of candidate ranges reported for `.ambiguous`.
    public static let maxAmbiguousMatches = 64
    /// Minimum whitespace-normalized UTF-16 quote length required before trusting a contextless
    /// quote-only fallback when original prefix and suffix context have both disappeared.
    public static let minContextlessFallbackQuoteUTF16Length = 24

    public let quote: String
    public let prefix: String
    public let suffix: String
    public let anchoredRevision: String
    public let surface: AnchorSurfaceKind
    public let utf16Range: NSRange

    public init(
        quote: String,
        prefix: String,
        suffix: String,
        anchoredRevision: String,
        surface: AnchorSurfaceKind,
        utf16Range: NSRange
    ) {
        self.quote = quote
        self.prefix = prefix
        self.suffix = suffix
        self.anchoredRevision = anchoredRevision
        self.surface = surface
        self.utf16Range = utf16Range
    }

    /// Captures a new immutable anchor from visible `text` at an exact UTF-16 `range`.
    /// Returns `nil` when `revision`, `text`, or `range` fails bounds, visibility, or UTF-16 boundary validation.
    /// `contextLength` controls the maximum UTF-16 context window captured on each side (clamped to `0...maxContextUTF16Length`).
    public static func capture(
        in text: String,
        range: NSRange,
        surface: AnchorSurfaceKind,
        revision: String,
        contextLength: Int = TextQuoteAnchor.defaultContextUTF16Length
    ) -> TextQuoteAnchor? {
        AnchorResolver.capture(
            in: text,
            range: range,
            surface: surface,
            revision: revision,
            contextLength: contextLength
        )
    }

    /// Resolves this immutable anchor against `text` at `revision`.
    /// Uses exact contextual uniqueness and returns `.ambiguous` rather than guessing when multiple plausible matches exist.
    /// Pass `ignoringRangeHint: true` to bypass the same-revision UTF-16 offset fast path and verify contextual uniqueness directly.
    public func resolve(
        in text: String,
        revision: String,
        ignoringRangeHint: Bool = false
    ) -> AnchorResolution {
        AnchorResolver.resolve(
            anchor: self,
            in: text,
            revision: revision,
            ignoringRangeHint: ignoringRangeHint
        )
    }

    /// Resolves multiple immutable anchors against `text` at `revision`, lazily sharing per-document buffers across the batch.
    public static func resolveBatch(
        _ anchors: [TextQuoteAnchor],
        in text: String,
        revision: String
    ) -> [AnchorResolution] {
        guard !anchors.isEmpty else {
            return []
        }
        var resolver = TextQuoteAnchorBatchResolver(text: text, revision: revision)
        return resolver.resolve(anchors)
    }

    /// Produces a fresh reattached anchor at a new confirmed UTF-16 `range` without mutating the original anchor.
    public func reattaching(
        in text: String,
        range: NSRange,
        revision: String,
        surface: AnchorSurfaceKind? = nil
    ) -> TextQuoteAnchor? {
        Self.capture(
            in: text,
            range: range,
            surface: surface ?? self.surface,
            revision: revision
        )
    }
}

/// Reusable per-document resolver that lazily shares UTF-16 and whitespace-normalized buffers across a batch of anchors.
/// Holds no global state; create one per document batch and discard when finished.
public struct TextQuoteAnchorBatchResolver {
    private var session: AnchorResolver.DocumentSession

    public init(text: String, revision: String) {
        self.session = AnchorResolver.DocumentSession(text: text, revision: revision)
    }

    /// Resolves a single immutable anchor against this resolver's document text and revision.
    /// Pass `ignoringRangeHint: true` to bypass the same-revision UTF-16 offset fast path.
    public mutating func resolve(
        _ anchor: TextQuoteAnchor,
        ignoringRangeHint: Bool = false
    ) -> AnchorResolution {
        session.resolve(anchor, ignoringRangeHint: ignoringRangeHint)
    }

    /// Resolves multiple immutable anchors in order against this resolver's document text and revision.
    public mutating func resolve(_ anchors: [TextQuoteAnchor]) -> [AnchorResolution] {
        var results: [AnchorResolution] = []
        results.reserveCapacity(anchors.count)
        for anchor in anchors {
            results.append(session.resolve(anchor))
        }
        return results
    }
}
