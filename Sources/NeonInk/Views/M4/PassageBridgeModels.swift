import AppKit
import Foundation
import NeonInkCore

// MARK: - Surface & Document Identity

/// Identifies the active reader surface backing a `PassageSelectionController`.
public enum PassageSurfaceKind: String, Codable, Equatable, Hashable, Sendable {
    case renderedMarkdown
    case markdownSource
    case htmlSource
    case isolatedHTML

    public var isHTMLWebSurface: Bool {
        self == .isolatedHTML
    }

    public var isTextViewSurface: Bool {
        self != .isolatedHTML
    }
}

/// Identifies a specific document load so replacements invalidate stale state and late callbacks.
public struct PassageDocumentIdentity: Equatable, Hashable, Sendable {
    public let surface: PassageSurfaceKind
    public let documentURL: URL?
    public let contentRevision: String?
    public let contentToken: String

    public init(
        surface: PassageSurfaceKind,
        documentURL: URL? = nil,
        contentRevision: String? = nil,
        contentToken: String
    ) {
        self.surface = surface
        self.documentURL = documentURL
        self.contentRevision = contentRevision
        self.contentToken = contentToken
    }
}

// MARK: - Selection State & On-Demand Snapshots

/// Indicates whether a retrieved selection came from live view selection or was preserved
/// across focus moving to a SwiftUI control (such as a toolbar button or inspector field).
public enum PassageSelectionSource: String, Codable, Equatable, Hashable, Sendable {
    case live
    case preservedAcrossFocusLoss
    case none
}

/// Intent attached to a selection action request from future UI/integration controls.
public enum PassageActionIntent: String, Codable, Equatable, Hashable, Sendable {
    case privateNote
    case sharedComment
    case reattach
    case inspect
}

/// Lightweight selection metadata updated on selection change without extracting full document text.
public struct PassageSelectionSummary: Equatable, Hashable, Sendable {
    public static let maxPreviewUTF16Length: Int = 240

    public let surface: PassageSurfaceKind?
    public let documentGeneration: UInt64
    public let documentURL: URL?
    public let contentRevision: String?
    public let hasSelection: Bool
    /// Exact UTF-16 range when available in O(1) (such as `NSTextView`).
    /// For isolated HTML this stays `nil` until retrieved on demand to avoid full-DOM walks per drag tick.
    public let utf16Range: NSRange?
    /// Bounded preview excerpt (at most `maxPreviewUTF16Length` UTF-16 units).
    public let previewText: String
    public let source: PassageSelectionSource

    public init(
        surface: PassageSurfaceKind?,
        documentGeneration: UInt64,
        documentURL: URL? = nil,
        contentRevision: String? = nil,
        hasSelection: Bool,
        utf16Range: NSRange? = nil,
        previewText: String = "",
        source: PassageSelectionSource
    ) {
        self.surface = surface
        self.documentGeneration = documentGeneration
        self.documentURL = documentURL
        self.contentRevision = contentRevision
        self.hasSelection = hasSelection
        self.utf16Range = utf16Range
        self.previewText = previewText
        self.source = source
    }

    public static func empty(
        surface: PassageSurfaceKind? = nil,
        documentGeneration: UInt64 = 0,
        documentURL: URL? = nil,
        contentRevision: String? = nil
    ) -> PassageSelectionSummary {
        PassageSelectionSummary(
            surface: surface,
            documentGeneration: documentGeneration,
            documentURL: documentURL,
            contentRevision: contentRevision,
            hasSelection: false,
            utf16Range: nil,
            previewText: "",
            source: .none
        )
    }

    public var isActionable: Bool {
        hasSelection && source != .none
    }
}

/// Full on-demand snapshot containing exact stable visible document text and exact UTF-16 selection range.
public struct PassageDocumentSnapshot: Equatable, Sendable {
    public let surface: PassageSurfaceKind
    public let documentGeneration: UInt64
    public let documentURL: URL?
    public let contentRevision: String?
    /// Exact stable visible document text in UTF-16 coordinates.
    public let visibleText: String
    /// Total UTF-16 length of `visibleText`.
    public let utf16Length: Int
    /// Exact UTF-16 selection range within `visibleText`, or `nil` when no selection exists.
    public let selectionRange: NSRange?
    /// Exact substring of `visibleText` covered by `selectionRange`, or `nil` when no selection exists.
    public let selectedText: String?
    public let selectionSource: PassageSelectionSource

    public init(
        surface: PassageSurfaceKind,
        documentGeneration: UInt64,
        documentURL: URL? = nil,
        contentRevision: String? = nil,
        visibleText: String,
        selectionRange: NSRange?,
        selectedText: String?,
        selectionSource: PassageSelectionSource
    ) {
        self.surface = surface
        self.documentGeneration = documentGeneration
        self.documentURL = documentURL
        self.contentRevision = contentRevision
        self.visibleText = visibleText
        self.utf16Length = (visibleText as NSString).length
        self.selectionRange = selectionRange
        self.selectedText = selectedText
        self.selectionSource = selectionSource
    }

    public var hasSelection: Bool {
        guard let selectionRange else { return false }
        return selectionRange.length > 0 && selectionSource != .none
    }

    /// Builds a matching `AnchorDocumentSnapshot` over `visibleText` using existing `NeonInkCore` utilities.
    public func makeAnchorDocumentSnapshot() -> AnchorDocumentSnapshot {
        switch surface {
        case .renderedMarkdown, .isolatedHTML:
            return .plainText(visibleText)
        case .markdownSource:
            return .markdownSource(visibleText)
        case .htmlSource:
            return .htmlSource(visibleText)
        }
    }
}

/// Result of on-demand visible document text extraction without requiring a selection.
public struct PassageVisibleTextSnapshot: Equatable, Sendable {
    public let surface: PassageSurfaceKind
    public let documentGeneration: UInt64
    public let documentURL: URL?
    public let contentRevision: String?
    public let visibleText: String
    public let utf16Length: Int

    public init(
        surface: PassageSurfaceKind,
        documentGeneration: UInt64,
        documentURL: URL? = nil,
        contentRevision: String? = nil,
        visibleText: String
    ) {
        self.surface = surface
        self.documentGeneration = documentGeneration
        self.documentURL = documentURL
        self.contentRevision = contentRevision
        self.visibleText = visibleText
        self.utf16Length = (visibleText as NSString).length
    }
}

// MARK: - Highlights & Navigation

/// Semantic visual category for rendered passage highlights.
public enum PassageHighlightRole: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case privateNote
    case sharedComment
    case activeSelection
    case jumpTarget
    case reattachCandidate
}

/// A resolved passage range to highlight on the active reader surface.
public struct PassageHighlight: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    /// UTF-16 range in the active surface's stable visible text.
    public let utf16Range: NSRange
    public let role: PassageHighlightRole
    public let isEmphasized: Bool

    public init(
        id: String,
        utf16Range: NSRange,
        role: PassageHighlightRole = .sharedComment,
        isEmphasized: Bool = false
    ) {
        self.id = id
        self.utf16Range = utf16Range
        self.role = role
        self.isEmphasized = isEmphasized
    }
}

/// Describes how highlights were rendered on the active reader surface.
public enum PassageHighlightMode: Equatable, Hashable, Sendable {
    case textLayoutAttributes
    case cssCustomHighlight
    case overlayRects
    case degradedScrollOnly(reason: String)
}

/// Outcome of applying highlights on the active reader surface.
public struct PassageHighlightResult: Equatable, Sendable {
    public let documentGeneration: UInt64
    public let appliedCount: Int
    public let skippedOutOfBoundsCount: Int
    public let mode: PassageHighlightMode

    public init(
        documentGeneration: UInt64,
        appliedCount: Int,
        skippedOutOfBoundsCount: Int,
        mode: PassageHighlightMode
    ) {
        self.documentGeneration = documentGeneration
        self.appliedCount = appliedCount
        self.skippedOutOfBoundsCount = skippedOutOfBoundsCount
        self.mode = mode
    }
}

/// Target specification for jumping from an edited Markdown buffer to the corresponding rendered paragraph.
public struct PassageParagraphJumpTarget: Equatable, Sendable {
    /// Edited Markdown source text when available.
    public let sourceText: String?
    /// Cursor offset or selection range in `sourceText` (UTF-16 coordinates).
    public let sourceUTF16Range: NSRange?
    /// Pre-extracted paragraph text or snippet when `sourceText` is omitted.
    public let paragraphText: String?
    /// Optional heading path context (e.g. `["Migration Plan", "Rollback"]`).
    public let headingPath: [String]
    /// Optional proportional fallback (`0...1`) when text cannot be matched directly.
    public let fallbackScrollFraction: Double?
    /// Optional highlight role applied transiently to the landed paragraph.
    public let highlightRole: PassageHighlightRole?
    /// Duration before clearing the transient jump highlight; `nil` keeps it until cleared.
    public let clearHighlightAfterSeconds: TimeInterval?

    public init(
        sourceText: String? = nil,
        sourceUTF16Range: NSRange? = nil,
        paragraphText: String? = nil,
        headingPath: [String] = [],
        fallbackScrollFraction: Double? = nil,
        highlightRole: PassageHighlightRole? = .jumpTarget,
        clearHighlightAfterSeconds: TimeInterval? = 2.0
    ) {
        self.sourceText = sourceText
        self.sourceUTF16Range = sourceUTF16Range
        self.paragraphText = paragraphText
        self.headingPath = headingPath
        self.fallbackScrollFraction = fallbackScrollFraction
        self.highlightRole = highlightRole
        self.clearHighlightAfterSeconds = clearHighlightAfterSeconds
    }

    public init(
        sourceText: String,
        sourceUTF16Offset: Int,
        headingPath: [String] = [],
        highlightRole: PassageHighlightRole? = .jumpTarget,
        clearHighlightAfterSeconds: TimeInterval? = 2.0
    ) {
        self.init(
            sourceText: sourceText,
            sourceUTF16Range: NSRange(location: max(0, sourceUTF16Offset), length: 0),
            paragraphText: nil,
            headingPath: headingPath,
            fallbackScrollFraction: nil,
            highlightRole: highlightRole,
            clearHighlightAfterSeconds: clearHighlightAfterSeconds
        )
    }

    public init(
        paragraphText: String,
        headingPath: [String] = [],
        fallbackScrollFraction: Double? = nil,
        highlightRole: PassageHighlightRole? = .jumpTarget,
        clearHighlightAfterSeconds: TimeInterval? = 2.0
    ) {
        self.init(
            sourceText: nil,
            sourceUTF16Range: nil,
            paragraphText: paragraphText,
            headingPath: headingPath,
            fallbackScrollFraction: fallbackScrollFraction,
            highlightRole: highlightRole,
            clearHighlightAfterSeconds: clearHighlightAfterSeconds
        )
    }
}

/// Resolved target range in rendered Markdown (or source text) for a post-edit paragraph jump.
public struct PassageParagraphResolution: Equatable, Sendable {
    public enum Strategy: String, Codable, Equatable, Hashable, Sendable {
        case exactInSection
        case normalizedInSection
        case fuzzyBlockInSection
        case exactInDocument
        case normalizedInDocument
        case fuzzyBlockInDocument
        case headingFallback
        case remapperFallback
        case proportionalFallback
    }

    public let utf16Range: NSRange
    public let blockIndex: Int?
    public let strategy: Strategy
    public let confidence: Double

    public init(
        utf16Range: NSRange,
        blockIndex: Int?,
        strategy: Strategy,
        confidence: Double
    ) {
        self.utf16Range = utf16Range
        self.blockIndex = blockIndex
        self.strategy = strategy
        self.confidence = min(max(0, confidence), 1)
    }
}

/// Outcome of a scroll/jump or highlight-and-jump operation.
public struct PassageNavigationResult: Equatable, Sendable {
    public let documentGeneration: UInt64
    public let surface: PassageSurfaceKind
    public let resolvedRange: NSRange
    public let didScroll: Bool
    public let highlightMode: PassageHighlightMode?
    public let resolutionStrategy: PassageParagraphResolution.Strategy?

    public init(
        documentGeneration: UInt64,
        surface: PassageSurfaceKind,
        resolvedRange: NSRange,
        didScroll: Bool,
        highlightMode: PassageHighlightMode? = nil,
        resolutionStrategy: PassageParagraphResolution.Strategy? = nil
    ) {
        self.documentGeneration = documentGeneration
        self.surface = surface
        self.resolvedRange = resolvedRange
        self.didScroll = didScroll
        self.highlightMode = highlightMode
        self.resolutionStrategy = resolutionStrategy
    }
}

// MARK: - Failures, Status, Events & Commands

/// Actionable failure states reported by the passage selection and highlight/navigation bridge.
public enum PassageBridgeFailure: Error, Equatable, Sendable {
    case noActiveSurface
    case surfaceNotReady(surface: PassageSurfaceKind, reason: String)
    case staleDocumentGeneration(expected: UInt64, current: UInt64)
    case emptyDocument
    case rangeOutOfBounds(requested: NSRange, documentUTF16Length: Int)
    case webKitBridgeUnavailable(reason: String)
    case webKitEvaluationFailed(reason: String)
    case invalidBridgePayload(reason: String)
    case paragraphResolutionFailed(reason: String)
    case unsupportedInCurrentSurface(operation: String, surface: PassageSurfaceKind)

    public var userFacingMessage: String {
        switch self {
        case .noActiveSurface:
            return "No document reader is currently active."
        case .surfaceNotReady(_, let reason):
            return reason.isEmpty ? "The document is still preparing. Try again once it finishes loading." : reason
        case .staleDocumentGeneration:
            return "The document changed before the passage action completed."
        case .emptyDocument:
            return "This document has no visible text to select or highlight."
        case .rangeOutOfBounds(let requested, let length):
            return "The requested passage (\(requested.location)..<\(NSMaxRange(requested))) is outside the document bounds (\(length) UTF-16 units)."
        case .webKitBridgeUnavailable(let reason):
            return reason.isEmpty ? "Passage selection is unavailable in this HTML preview." : reason
        case .webKitEvaluationFailed(let reason):
            return "Could not access the isolated HTML passage bridge (\(reason))."
        case .invalidBridgePayload(let reason):
            return "The isolated HTML passage bridge returned an unexpected response (\(reason))."
        case .paragraphResolutionFailed(let reason):
            return reason.isEmpty ? "Could not locate the corresponding rendered paragraph." : reason
        case .unsupportedInCurrentSurface(let operation, let surface):
            return "\(operation) is not supported in \(surface.rawValue)."
        }
    }
}

/// Observable lifecycle state of the active bridge attached to `PassageSelectionController`.
public enum PassageBridgeStatus: Equatable, Sendable {
    case detached
    case preparing(surface: PassageSurfaceKind)
    case ready(surface: PassageSurfaceKind, documentGeneration: UInt64)
    case degraded(surface: PassageSurfaceKind, documentGeneration: UInt64, message: String)
    case failed(PassageBridgeFailure)
}

/// Reason a controller generation was reset.
public enum PassageResetReason: String, Codable, Equatable, Hashable, Sendable {
    case documentReplaced
    case surfaceChanged
    case surfaceDetached
    case previewFailed
    case manualReset
}

/// Typed events emitted by `PassageSelectionController` to integration listeners (never via global NotificationCenter).
public enum PassageBridgeEvent: Equatable, Sendable {
    case surfaceReady(
        surface: PassageSurfaceKind,
        documentGeneration: UInt64,
        documentURL: URL?,
        contentRevision: String?
    )
    case surfaceReset(documentGeneration: UInt64, reason: PassageResetReason)
    case selectionChanged(PassageSelectionSummary)
    case selectionCleared(documentGeneration: UInt64)
    case selectionActionRequested(intent: PassageActionIntent, summary: PassageSelectionSummary)
    case highlightsApplied(PassageHighlightResult)
    case navigationCompleted(PassageNavigationResult)
    case bridgeDegraded(surface: PassageSurfaceKind, message: String)
    case bridgeFailed(PassageBridgeFailure)
}

/// High-level commands that future integration layers can dispatch through `PassageSelectionController`.
public enum PassageCommand: Equatable, Sendable {
    case captureSelection(intent: PassageActionIntent)
    case captureVisibleText
    case setHighlights([PassageHighlight])
    case clearHighlights
    case highlightAndJump(
        range: NSRange,
        role: PassageHighlightRole,
        emphasize: Bool,
        clearAfterSeconds: TimeInterval?
    )
    case jumpToRange(NSRange)
    case jumpToRenderedParagraph(PassageParagraphJumpTarget)
    case clearSelection
}

/// Result returned when executing a `PassageCommand`.
public enum PassageCommandResult: Equatable, Sendable {
    case snapshot(PassageDocumentSnapshot)
    case visibleText(PassageVisibleTextSnapshot)
    case highlights(PassageHighlightResult)
    case navigation(PassageNavigationResult)
    case selectionCleared
}

// MARK: - Highlight Color Helpers

/// Produces theme-aware colors for passage highlights in both AppKit (`NSColor`) and isolated HTML CSS (`rgba(...)`).
public enum PassageHighlightPalette {
    public struct RoleColors: Sendable {
        public let backgroundHex: HexColor
        public let backgroundAlpha: Double
        public let underlineHex: HexColor
        public let underlineAlpha: Double

        public var nsBackgroundColor: NSColor {
            backgroundHex.nsColor.withAlphaComponent(CGFloat(backgroundAlpha))
        }

        public var nsUnderlineColor: NSColor {
            underlineHex.nsColor.withAlphaComponent(CGFloat(underlineAlpha))
        }

        public var cssRGBA: String {
            let r = Int((min(max(backgroundHex.red, 0), 1) * 255).rounded())
            let g = Int((min(max(backgroundHex.green, 0), 1) * 255).rounded())
            let b = Int((min(max(backgroundHex.blue, 0), 1) * 255).rounded())
            let a = String(format: "%.2f", min(max(backgroundAlpha, 0), 1))
            return "rgba(\(r), \(g), \(b), \(a))"
        }
    }

    private static let privateNoteGold = HexColor("#EAB308")!
    private static let reattachOrange = HexColor("#F97316")!

    public static func colors(
        for role: PassageHighlightRole,
        isEmphasized: Bool,
        themeColors: ThemePaletteColors
    ) -> RoleColors {
        switch role {
        case .privateNote:
            return RoleColors(
                backgroundHex: privateNoteGold,
                backgroundAlpha: isEmphasized ? 0.36 : 0.20,
                underlineHex: privateNoteGold,
                underlineAlpha: isEmphasized ? 0.85 : 0.55
            )
        case .sharedComment:
            return RoleColors(
                backgroundHex: themeColors.accent,
                backgroundAlpha: isEmphasized ? 0.34 : 0.17,
                underlineHex: themeColors.accent,
                underlineAlpha: isEmphasized ? 0.85 : 0.50
            )
        case .activeSelection:
            return RoleColors(
                backgroundHex: themeColors.selection,
                backgroundAlpha: isEmphasized ? 0.65 : 0.45,
                underlineHex: themeColors.accent,
                underlineAlpha: isEmphasized ? 0.70 : 0.35
            )
        case .jumpTarget:
            return RoleColors(
                backgroundHex: themeColors.accent,
                backgroundAlpha: isEmphasized ? 0.36 : 0.26,
                underlineHex: themeColors.accent,
                underlineAlpha: 0.80
            )
        case .reattachCandidate:
            return RoleColors(
                backgroundHex: reattachOrange,
                backgroundAlpha: isEmphasized ? 0.38 : 0.22,
                underlineHex: reattachOrange,
                underlineAlpha: isEmphasized ? 0.90 : 0.60
            )
        }
    }

    /// Generates a bounded, deterministic dictionary of CSS `rgba(...)` strings keyed by bucket name
    /// (`"<role>"` and `"<role>-emph"`) for passing into `WKWebView.callAsyncJavaScript` arguments.
    public static func cssPaletteDictionary(for themeColors: ThemePaletteColors) -> [String: String] {
        var palette: [String: String] = [:]
        for role in PassageHighlightRole.allCases {
            palette[role.rawValue] = colors(for: role, isEmphasized: false, themeColors: themeColors).cssRGBA
            palette["\(role.rawValue)-emph"] = colors(for: role, isEmphasized: true, themeColors: themeColors).cssRGBA
        }
        return palette
    }
}
