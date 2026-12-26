import AppKit
import Foundation
import MarkdownKit
import NeonInkCore
import NeonInkLinks

public struct RenderedBlock: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case heading(level: Int, slug: String, title: String, headingPath: [String])
        case codeBlock(language: String?)
        case table
        case blockquote
        case list
        case thematicBreak
        case paragraph
    }

    public let index: Int
    public let range: NSRange
    public let kind: Kind
    public let plainTextSnippet: String

    public init(
        index: Int,
        range: NSRange,
        kind: Kind,
        plainTextSnippet: String
    ) {
        self.index = index
        self.range = range
        self.kind = kind
        self.plainTextSnippet = plainTextSnippet
    }
}

public struct RenderedHeading: Identifiable, Equatable, Sendable {
    public var id: String { outline.id }
    public let outline: OutlineHeading
    public let range: NSRange

    public init(outline: OutlineHeading, range: NSRange) {
        self.outline = outline
        self.range = range
    }
}

public struct RenderedMermaidDiagram: Identifiable, Equatable, Sendable {
    public let id: String
    public let index: Int
    public let range: NSRange
    public let sourceRange: NSRange
    public let attachmentRange: NSRange
    public let source: String
    public let estimatedHeight: CGFloat

    public init(
        id: String,
        index: Int,
        range: NSRange,
        sourceRange: NSRange,
        attachmentRange: NSRange,
        source: String,
        estimatedHeight: CGFloat
    ) {
        self.id = id
        self.index = index
        self.range = range
        self.sourceRange = sourceRange
        self.attachmentRange = attachmentRange
        self.source = source
        self.estimatedHeight = estimatedHeight
    }

    public static func estimateHeight(for source: String, contentWidth: CGFloat) -> CGFloat {
        let width = max(240, contentWidth.isFinite ? contentWidth : 640)
        let lines = source.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }
        guard !lines.isEmpty else { return 0 }
        let header = lines.first?.lowercased() ?? ""
        if header.hasPrefix("pie") { return min(max(220, ceil(width * 0.44)), 320) }
        let horiz = header.hasPrefix("flowchart lr") || header.hasPrefix("flowchart rl")
            || header.hasPrefix("graph lr") || header.hasPrefix("graph rl")
        let perLine: CGFloat = horiz ? 12 : (header.hasPrefix("gantt") ? 22 : 18)
        return min(max(180, ceil(180 + CGFloat(lines.count) * perLine)), horiz ? 360 : 460)
    }
}

/// Transparent layout-reservation attachment for Mermaid blocks so the reader can
/// reserve and adapt vertical height without mutating UTF-16 text offsets.
public final class MermaidPlaceholderAttachment: NSTextAttachment {
    public init(reservedSize: CGSize) {
        super.init(data: nil, ofType: nil)
        image = nil
        if reservedSize.height > 0, reservedSize.height.isFinite {
            let safeW = (reservedSize.width.isFinite && reservedSize.width > 0) ? reservedSize.width : 1
            bounds = CGRect(x: 0, y: 0, width: max(1, safeW), height: reservedSize.height)
        } else {
            bounds = .zero
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override public func image(forBounds _: CGRect, textContainer _: NSTextContainer?, characterIndex _: Int) -> NSImage? { nil }

    override public func attachmentBounds(
        for textContainer: NSTextContainer?,
        proposedLineFragment _: CGRect,
        glyphPosition _: CGPoint,
        characterIndex _: Int
    ) -> CGRect {
        guard bounds.height > 0, bounds.height.isFinite else { return .zero }
        let maxW = textContainer.map { max(1, $0.size.width - $0.lineFragmentPadding * 2) } ?? max(1, bounds.width)
        return CGRect(x: 0, y: 0, width: min(max(1, bounds.width), maxW), height: bounds.height)
    }
}

public struct RenderedMarkdownDocument: @unchecked Sendable {
    public static let empty = RenderedMarkdownDocument(
        attributedString: NSAttributedString(),
        blocks: [],
        headings: [],
        codeBlockRanges: [],
        blockquoteRanges: [],
        mermaidDiagrams: []
    )

    public let attributedString: NSAttributedString
    public let blocks: [RenderedBlock]
    public let headings: [RenderedHeading]
    public let codeBlockRanges: [NSRange]
    public let blockquoteRanges: [NSRange]
    public let mermaidDiagrams: [RenderedMermaidDiagram]
    /// An embedded file can change while the Markdown stays the same.
    public let hasEmbeddedFiles: Bool

    public init(
        attributedString: NSAttributedString,
        blocks: [RenderedBlock],
        headings: [RenderedHeading],
        codeBlockRanges: [NSRange],
        blockquoteRanges: [NSRange],
        mermaidDiagrams: [RenderedMermaidDiagram] = [],
        hasEmbeddedFiles: Bool = false
    ) {
        self.attributedString = attributedString
        self.blocks = blocks
        self.headings = headings
        self.codeBlockRanges = codeBlockRanges
        self.blockquoteRanges = blockquoteRanges
        self.mermaidDiagrams = mermaidDiagrams
        self.hasEmbeddedFiles = hasEmbeddedFiles
    }

    public func heading(forSlug slug: String) -> RenderedHeading? {
        if slug.contains("#") {
            let path = slug.components(separatedBy: "#").map(OutlineHeading.makeSlug)
            return headings.first { $0.outline.headingPath.suffix(path.count).map(OutlineHeading.makeSlug) == path }
        }
        if let exact = headings.first(where: { $0.outline.slug == slug }) {
            return exact
        }
        let lowered = slug.lowercased()
        if let caseInsensitive = headings.first(where: { $0.outline.slug.lowercased() == lowered }) {
            return caseInsensitive
        }
        let normalized = OutlineHeading.makeSlug(from: slug)
        return headings.first(where: { $0.outline.slug == normalized })
    }

    public func activeHeading(atCharacterOffset offset: Int) -> RenderedHeading? {
        guard !headings.isEmpty else { return nil }
        let clamped = max(0, offset)
        var active: RenderedHeading?
        for heading in headings {
            if heading.range.location <= clamped {
                active = heading
            } else {
                break
            }
        }
        return active
    }

    public func makeReadingAnchor(atCharacterOffset offset: Int, scrollFraction: Double) -> ReadingAnchor {
        let totalLength = attributedString.length
        guard totalLength > 0 else {
            return ReadingAnchor(
                headingPath: [],
                snippet: "",
                characterOffset: 0,
                scrollFraction: scrollFraction
            )
        }

        let clampedOffset = min(max(0, offset), totalLength - 1)
        let headingPath = activeHeading(atCharacterOffset: clampedOffset)?.outline.headingPath ?? []
        let snippet = extractAnchorSnippet(at: clampedOffset)

        return ReadingAnchor(
            headingPath: headingPath,
            snippet: snippet,
            characterOffset: clampedOffset,
            scrollFraction: scrollFraction
        )
    }

    public func resolveCharacterOffset(for anchor: ReadingAnchor) -> Int {
        let totalLength = attributedString.length
        guard totalLength > 0 else { return 0 }

        let nsString = attributedString.string as NSString
        let trimmedSnippet = anchor.snippet.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Match heading by headingPath (exact path first, then last heading title)
        if let matchedIndex = findMatchingHeadingIndex(for: anchor.headingPath) {
            let matchedHeading = headings[matchedIndex]

            if !trimmedSnippet.isEmpty {
                // Search within immediate section (up to the next heading)
                let immediateEnd = matchedIndex + 1 < headings.count
                    ? headings[matchedIndex + 1].range.location
                    : totalLength
                let immediateRange = clampedNSRange(
                    location: matchedHeading.range.location,
                    end: immediateEnd,
                    totalLength: totalLength
                )
                if let location = searchSnippet(trimmedSnippet, in: nsString, range: immediateRange) {
                    return location
                }

                // Widen search to the full parent section (up to next heading of same or higher level)
                let sectionEnd = findSectionEnd(afterHeadingAt: matchedIndex, totalLength: totalLength)
                let sectionRange = clampedNSRange(
                    location: matchedHeading.range.location,
                    end: sectionEnd,
                    totalLength: totalLength
                )
                if sectionRange.length > immediateRange.length,
                   let location = searchSnippet(trimmedSnippet, in: nsString, range: sectionRange) {
                    return location
                }

                // Fallback: snippet may have moved elsewhere in the document
                let fullRange = NSRange(location: 0, length: totalLength)
                if let location = searchSnippet(trimmedSnippet, in: nsString, range: fullRange) {
                    return location
                }
            }

            return min(max(0, matchedHeading.range.location), totalLength - 1)
        }

        // 2. No heading matched: search nearby characterOffset first, then anywhere in document
        if !trimmedSnippet.isEmpty {
            let clampedHint = min(max(0, anchor.characterOffset), totalLength - 1)
            let nearbyRadius = 4_000
            let nearbyStart = max(0, clampedHint - nearbyRadius)
            let nearbyEnd = min(totalLength, clampedHint + nearbyRadius)
            let nearbyRange = NSRange(location: nearbyStart, length: max(0, nearbyEnd - nearbyStart))
            if let location = searchSnippet(trimmedSnippet, in: nsString, range: nearbyRange) {
                return location
            }

            let fullRange = NSRange(location: 0, length: totalLength)
            if let location = searchSnippet(trimmedSnippet, in: nsString, range: fullRange) {
                return location
            }
        }

        // 3. Fallback: clamped characterOffset or scrollFraction
        if anchor.characterOffset > 0 && anchor.characterOffset < totalLength {
            return anchor.characterOffset
        }
        if anchor.scrollFraction > 0 {
            let estimated = Int((Double(totalLength - 1) * anchor.scrollFraction).rounded())
            return min(max(0, estimated), totalLength - 1)
        }
        return min(max(0, anchor.characterOffset), totalLength - 1)
    }

    // MARK: - Anchor Helpers

    private func extractAnchorSnippet(at offset: Int) -> String {
        let nsString = attributedString.string as NSString
        let totalLength = nsString.length
        guard totalLength > 0 else { return "" }

        let windowLength = min(160, totalLength - offset)
        if windowLength > 0 {
            let raw = nsString.substring(with: NSRange(location: offset, length: windowLength))
            if let snippet = firstMeaningfulLine(in: raw) {
                return snippet
            }
        }

        // Look slightly backward if offset landed at trailing whitespace/newline
        let backStart = max(0, offset - 160)
        if offset > backStart {
            let rawBack = nsString.substring(with: NSRange(location: backStart, length: offset - backStart))
            if let snippet = lastMeaningfulLine(in: rawBack) {
                return snippet
            }
        }

        if let block = blocks.first(where: { NSLocationInRange(offset, $0.range) }),
           !block.plainTextSnippet.isEmpty {
            return String(block.plainTextSnippet.prefix(96))
        }
        return ""
    }

    private func firstMeaningfulLine(in text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return String(trimmed.prefix(96))
            }
        }
        return nil
    }

    private func lastMeaningfulLine(in text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return String(trimmed.prefix(96))
            }
        }
        return nil
    }

    private func findMatchingHeadingIndex(for headingPath: [String]) -> Int? {
        guard !headingPath.isEmpty, !headings.isEmpty else { return nil }

        // Exact full heading path match
        if let exact = headings.firstIndex(where: { $0.outline.headingPath == headingPath }) {
            return exact
        }

        // Case-insensitive full heading path match
        let lowerPath = headingPath.map { $0.lowercased() }
        if let caseInsensitive = headings.firstIndex(where: {
            $0.outline.headingPath.map { $0.lowercased() } == lowerPath
        }) {
            return caseInsensitive
        }

        // Match by last heading title (exact, then case-insensitive)
        guard let lastTitle = headingPath.last else { return nil }
        if let exactTitle = headings.firstIndex(where: { $0.outline.title == lastTitle }) {
            return exactTitle
        }
        let lowerTitle = lastTitle.lowercased()
        return headings.firstIndex(where: { $0.outline.title.lowercased() == lowerTitle })
    }

    private func findSectionEnd(afterHeadingAt index: Int, totalLength: Int) -> Int {
        let level = headings[index].outline.level
        if index + 1 < headings.count {
            for candidate in headings[(index + 1)...] {
                if candidate.outline.level <= level {
                    return candidate.range.location
                }
            }
        }
        return totalLength
    }

    private func clampedNSRange(location: Int, end: Int, totalLength: Int) -> NSRange {
        let safeStart = min(max(0, location), totalLength)
        let safeEnd = min(max(safeStart, end), totalLength)
        return NSRange(location: safeStart, length: safeEnd - safeStart)
    }

    private func searchSnippet(_ snippet: String, in nsString: NSString, range: NSRange) -> Int? {
        guard !snippet.isEmpty, range.length > 0 else { return nil }

        let exact = nsString.range(of: snippet, options: [], range: range)
        if exact.location != NSNotFound {
            return exact.location
        }

        let caseInsensitive = nsString.range(of: snippet, options: [.caseInsensitive], range: range)
        if caseInsensitive.location != NSNotFound {
            return caseInsensitive.location
        }

        // Try shorter prefix if the tail of the snippet was edited
        if snippet.count > 32 {
            let prefix = String(snippet.prefix(32))
            let prefixMatch = nsString.range(of: prefix, options: [.caseInsensitive], range: range)
            if prefixMatch.location != NSNotFound {
                return prefixMatch.location
            }
        }

        return nil
    }
}

public enum MarkdownDocumentRenderer {
    public static let localOnlyImagePolicy = ImageLoadingPolicy(
        allowedRemoteSchemes: [],
        allowsLocalFileURLs: true,
        allowsRelativeFilePaths: false,
        maximumResponseBytes: 16 * 1024 * 1024
    )

    private static let listMarkerRegex: NSRegularExpression = {
        // Matches bullet, task checkbox, or ordered list prefix at the start of any line.
        try! NSRegularExpression(
            pattern: #"^[ \t]*(• |☑ |☐ |\d+\. )"#,
            options: [.anchorsMatchLines]
        )
    }()

    public static func makeMarkdownKitTheme(from snapshot: ResolvedThemeSnapshot) -> MarkdownKit.Theme {
        let colors = snapshot.colors
        let typeface = snapshot.typography.typeface
        let baseSize = CGFloat(snapshot.typography.fontSize)
        let lineMultiple = CGFloat(snapshot.typography.lineSpacingMultiple)

        let h1Font = typeface.nsFont(size: baseSize * 2.05, weight: .bold)
        let h2Font = typeface.nsFont(size: baseSize * 1.52, weight: .bold)
        let h3Font = typeface.nsFont(size: baseSize * 1.24, weight: .semibold)
        let bodyFont = typeface.nsFont(size: baseSize, weight: .regular)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(11, baseSize * 0.88), weight: .regular)

        let typography = MarkdownKit.Theme.Typography(
            header1: TypographyToken(
                font: h1Font,
                lineHeightMultiple: max(1.15, lineMultiple * 0.85),
                paragraphSpacing: baseSize * 0.6
            ),
            header2: TypographyToken(
                font: h2Font,
                lineHeightMultiple: max(1.18, lineMultiple * 0.88),
                paragraphSpacing: baseSize * 0.5
            ),
            header3: TypographyToken(
                font: h3Font,
                lineHeightMultiple: max(1.2, lineMultiple * 0.92),
                paragraphSpacing: baseSize * 0.4
            ),
            paragraph: TypographyToken(
                font: bodyFont,
                lineHeightMultiple: lineMultiple,
                paragraphSpacing: baseSize * 0.72
            ),
            codeBlock: TypographyToken(
                font: codeFont,
                lineHeightMultiple: max(1.25, lineMultiple * 0.9),
                paragraphSpacing: baseSize * 0.5
            )
        )

        let linkNSColor = snapshot.useExtendedPalette ? colors.link.nsColor : colors.accent.nsColor
        let blockquoteBarColor = snapshot.useExtendedPalette ? colors.blockquoteBar.nsColor : colors.accent.nsColor
        let blockquoteTextColor = snapshot.useExtendedPalette ? colors.blockquoteText.nsColor : colors.mutedText.nsColor

        let mkColors = MarkdownKit.Theme.Colors(
            textColor: ColorToken(foreground: colors.text.nsColor, background: .clear),
            codeColor: ColorToken(foreground: colors.codeText.nsColor, background: colors.codeBackground.nsColor),
            inlineCodeColor: ColorToken(foreground: colors.inlineCodeText.nsColor, background: colors.inlineCodeBackground.nsColor),
            tableColor: ColorToken(foreground: colors.tableBorder.nsColor, background: colors.tableHeaderBackground.nsColor),
            linkColor: ColorToken(foreground: linkNSColor, background: .clear),
            blockQuoteColor: ColorToken(foreground: blockquoteBarColor, background: blockquoteTextColor),
            thematicBreakColor: ColorToken(foreground: colors.border.nsColor, background: .clear)
        )

        let syntaxColors: MarkdownKit.Theme.SyntaxColors
        if snapshot.useExtendedPalette {
            syntaxColors = MarkdownKit.Theme.SyntaxColors(
                keyword: colors.syntaxKeyword.nsColor,
                string: colors.syntaxString.nsColor,
                type: colors.syntaxType.nsColor,
                call: colors.syntaxCall.nsColor,
                number: colors.syntaxNumber.nsColor,
                comment: colors.syntaxComment.nsColor,
                property: colors.syntaxProperty.nsColor,
                dotAccess: colors.syntaxProperty.nsColor,
                preprocessing: colors.syntaxPreprocessing.nsColor
            )
        } else {
            let textColor = colors.text.nsColor
            let accentColor = colors.accent.nsColor
            let mutedColor = colors.mutedText.nsColor
            syntaxColors = MarkdownKit.Theme.SyntaxColors(
                keyword: accentColor,
                string: blend(textColor, with: mutedColor, fraction: 0.35),
                type: blend(textColor, with: accentColor, fraction: 0.45),
                call: blend(textColor, with: accentColor, fraction: 0.35),
                number: blend(textColor, with: accentColor, fraction: 0.5),
                comment: mutedColor,
                property: blend(textColor, with: mutedColor, fraction: 0.25),
                dotAccess: blend(textColor, with: mutedColor, fraction: 0.25),
                preprocessing: blend(accentColor, with: mutedColor, fraction: 0.5)
            )
        }

        let codeBlockStyle = MarkdownKit.Theme.CodeBlockStyle(
            labelFont: NSFont.monospacedSystemFont(ofSize: max(10, baseSize * 0.72), weight: .semibold),
            labelParagraphSpacing: 6
        )

        let tableStyle = MarkdownKit.Theme.TableStyle(
            fontSize: max(12, baseSize * 0.92)
        )

        return MarkdownKit.Theme(
            typography: typography,
            colors: mkColors,
            codeBlock: codeBlockStyle,
            table: tableStyle,
            syntaxColors: syntaxColors
        )
    }

    public static func render(
        document: DocumentNode,
        outline: [OutlineHeading],
        snapshot: ResolvedThemeSnapshot,
        contentWidth: CGFloat, images: WikiImages? = nil
    ) async -> RenderedMarkdownDocument {
        if Task.isCancelled {
            return .empty
        }

        let mkTheme = makeMarkdownKitTheme(from: snapshot)
        let mkAppearance: MarkdownAppearance = snapshot.theme.appearance == .dark ? .dark : .light
        let effectiveWidth = max(280, contentWidth)
        let proseInset = snapshot.typography.measure == .comfortable
            ? max(0, floor((effectiveWidth - snapshot.typography.proseWidth) / 2)) : 0

        let solver = LayoutSolver(
            theme: mkTheme,
            imageLoadingPolicy: localOnlyImagePolicy,
            appearance: mkAppearance
        )
        var markers = [String: LocalImage]()
        var hasEmbeddedFiles = false
        let prepared = prepareAttachments(document, context: images?.context, markers: &markers)
        let rootLayout = await solver.solve(node: prepared, constrainedToWidth: effectiveWidth)

        if Task.isCancelled {
            return .empty
        }

        let fullText = NSMutableAttributedString()
        var blocks: [RenderedBlock] = []
        var headings: [RenderedHeading] = []
        var codeBlockRanges: [NSRange] = []
        var blockquoteRanges: [NSRange] = []
        var mermaidDiagrams: [RenderedMermaidDiagram] = []

        blocks.reserveCapacity(rootLayout.children.count)
        headings.reserveCapacity(outline.count)

        let colors = snapshot.colors
        let baseSize = CGFloat(snapshot.typography.fontSize)
        let effectiveLinkColor = snapshot.useExtendedPalette ? colors.link.nsColor : colors.accent.nsColor

        var outlineCursor = 0
        var previousEndedWithNewline = false
        var previousWasTable = false

        for childLayout in rootLayout.children {
            if Task.isCancelled {
                return .empty
            }

            guard let rawAttributed = childLayout.attributedString, rawAttributed.length > 0 else {
                continue
            }

            let node = childLayout.node
            let blockAttr = NSMutableAttributedString(attributedString: rawAttributed)
            let isFirstBlock = fullText.length == 0
            let isTable = node is TableNode

            // Append separator after previous block without corrupting NSTextTableBlock paragraphs.
            if !isFirstBlock {
                if !previousEndedWithNewline {
                    let separator = makeBlockSeparator(matchingEndOf: fullText)
                    fullText.append(separator)
                } else if previousWasTable && isTable {
                    let spacer = makeTableSpacer(baseSize: baseSize)
                    fullText.append(spacer)
                }
            }

            var blockKind: RenderedBlock.Kind
            var matchedTopLevelOutline: OutlineHeading?
            var mermaidMeta: (source: String, estimatedHeight: CGFloat, snippet: String)?

            if let header = node as? HeaderNode {
                let resolvedOutline = matchOutlineHeading(
                    for: header,
                    in: outline,
                    cursor: &outlineCursor
                )
                matchedTopLevelOutline = resolvedOutline
                styleHeader(
                    blockAttr,
                    level: header.level,
                    isFirstBlock: isFirstBlock,
                    snapshot: snapshot
                )
                blockKind = .heading(
                    level: header.level,
                    slug: resolvedOutline.slug,
                    title: resolvedOutline.title,
                    headingPath: resolvedOutline.headingPath
                )
            } else if node is CodeBlockNode || node is DiagramNode {
                // DocumentLoader keeps fenced code as CodeBlockNode. Also support
                // parsed documents supplied with MarkdownKit's diagram plugin.
                let code = node as? CodeBlockNode
                let diagram = node as? DiagramNode
                let language = code?.language ?? diagram?.language.rawValue
                styleCodeBlock(blockAttr, language: language, mkTheme: mkTheme, snapshot: snapshot)
                blockKind = .codeBlock(language: language)
                if language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "mermaid",
                   let source = code?.code ?? diagram?.source,
                   !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let snippet = blockAttr.string
                    let estimatedHeight = RenderedMermaidDiagram.estimateHeight(for: source, contentWidth: effectiveWidth)
                    appendMermaidPlaceholderSpacer(
                        to: blockAttr,
                        estimatedTotalHeight: estimatedHeight,
                        contentWidth: effectiveWidth,
                        mkTheme: mkTheme,
                        snapshot: snapshot
                    )
                    mermaidMeta = (source, estimatedHeight, snippet)
                }
            } else if isTable {
                styleReadingTable(blockAttr, snapshot: snapshot, width: max(120, contentWidth), sideInset: proseInset)
                restoreTableTags(in: blockAttr, from: node)
                annotateTableLinks(in: blockAttr, from: node)
                blockKind = .table
            } else if node is BlockQuoteNode {
                styleBlockQuote(
                    blockAttr,
                    snapshot: snapshot,
                    mkTheme: mkTheme
                )
                blockKind = .blockquote
            } else if node is ListNode {
                if snapshot.useExtendedPalette {
                    tintListMarkers(in: blockAttr, color: colors.listMarker.nsColor)
                }
                blockKind = .list
            } else if node is ThematicBreakNode {
                styleThematicBreak(blockAttr, snapshot: snapshot)
                blockKind = .thematicBreak
            } else {
                blockKind = .paragraph
            }

            if proseInset > 0 {
                switch blockKind {
                case .codeBlock, .table: break
                default:
                    if !blockAttr.containsAttachments { insetProse(blockAttr, by: proseInset) }
                }
            }

            if let images, await embedImages(in: blockAttr, using: images, markers: markers, width: contentWidth - 2 * proseInset) {
                hasEmbeddedFiles = true
            }

            // Ensure comfortable breathing room when a non-table block follows a table.
            if previousWasTable && !isTable {
                applyMinimumTopSpacing(baseSize * 0.65, toFirstParagraphOf: blockAttr)
            }

            // Always keep links underlined and colored cleanly in both standard and extended modes.
            enforceLinkStyling(in: blockAttr, linkColor: effectiveLinkColor)

            let blockStart = fullText.length
            fullText.append(blockAttr)
            let blockRange = NSRange(location: blockStart, length: blockAttr.length)

            if let matchedTopLevelOutline {
                headings.append(RenderedHeading(outline: matchedTopLevelOutline, range: blockRange))
            } else if !(node is HeaderNode) {
                // Record any nested headings (e.g., inside blockquotes or details) so outline navigation remains complete.
                let nestedHeaders = collectNestedHeaders(in: node)
                for nestedHeader in nestedHeaders {
                    let nestedOutline = matchOutlineHeading(
                        for: nestedHeader,
                        in: outline,
                        cursor: &outlineCursor
                    )
                    let nestedRange = locateNestedHeadingRange(
                        title: nestedOutline.title,
                        in: blockAttr,
                        blockStart: blockStart
                    ) ?? blockRange
                    headings.append(RenderedHeading(outline: nestedOutline, range: nestedRange))
                }
            }

            if let mermaid = mermaidMeta {
                let index = mermaidDiagrams.count
                mermaidDiagrams.append(
                    RenderedMermaidDiagram(
                        id: "mermaid-\(index)",
                        index: index,
                        range: blockRange,
                        sourceRange: NSRange(location: blockStart, length: max(0, blockRange.length - 2)),
                        attachmentRange: NSRange(location: NSMaxRange(blockRange) - 1, length: 1),
                        source: mermaid.source,
                        estimatedHeight: mermaid.estimatedHeight
                    )
                )
            }

            if node is CodeBlockNode || node is DiagramNode {
                codeBlockRanges.append(blockRange)
            } else if node is BlockQuoteNode {
                blockquoteRanges.append(blockRange)
            }

            let snippet = makePlainTextSnippet(from: mermaidMeta?.snippet ?? blockAttr.string)
            blocks.append(
                RenderedBlock(
                    index: blocks.count,
                    range: blockRange,
                    kind: blockKind,
                    plainTextSnippet: snippet
                )
            )

            previousEndedWithNewline = blockAttr.string.hasSuffix("\n")
            previousWasTable = isTable
        }

        if Task.isCancelled {
            return .empty
        }

        let immutableAttributedString = NSAttributedString(attributedString: fullText)
        return RenderedMarkdownDocument(
            attributedString: immutableAttributedString,
            blocks: blocks,
            headings: headings,
            codeBlockRanges: codeBlockRanges,
            blockquoteRanges: blockquoteRanges,
            mermaidDiagrams: mermaidDiagrams,
            hasEmbeddedFiles: hasEmbeddedFiles || !markers.isEmpty
        )
    }

    public static func makeSourceAttributedString(
        text: String,
        snapshot: ResolvedThemeSnapshot
    ) -> NSAttributedString {
        let baseSize = CGFloat(snapshot.typography.fontSize)
        let lineMultiple = CGFloat(snapshot.typography.lineSpacingMultiple)
        let monoFont = NSFont.monospacedSystemFont(ofSize: max(11, baseSize * 0.9), weight: .regular)

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineHeightMultiple = max(1.25, lineMultiple * 0.92)
        paragraphStyle.lineBreakMode = .byWordWrapping

        let attributes: [NSAttributedString.Key: Any] = [
            .font: monoFont,
            .foregroundColor: snapshot.colors.text.nsColor,
            .paragraphStyle: paragraphStyle
        ]
        return NSAttributedString(string: text, attributes: attributes)
    }

    // MARK: - Block Styling Helpers

    private static func insetProse(_ text: NSMutableAttributedString, by amount: CGFloat) {
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            let original = value as? NSParagraphStyle ?? .default
            guard original.textBlocks.isEmpty, let style = original.mutableCopy() as? NSMutableParagraphStyle else { return }
            style.firstLineHeadIndent += amount
            style.headIndent += amount
            if style.tailIndent <= 0 { style.tailIndent -= amount }
            text.addAttribute(.paragraphStyle, value: style, range: range)
        }
    }

    /// Keep native text-table semantics, selection, and the author's column alignment.
    /// Only compact tables lose the vertical grid. Large matrices keep the full grid.
    private static func styleReadingTable(
        _ text: NSMutableAttributedString, snapshot: ResolvedThemeSnapshot, width: CGFloat, sideInset: CGFloat
    ) {
        let all = NSRange(location: 0, length: text.length)
        var cells: [(NSParagraphStyle, NSTextTableBlock, NSRange)] = []
        var dense = false
        text.enumerateAttribute(.paragraphStyle, in: all) { value, range, stop in
            guard let style = value as? NSParagraphStyle, let block = style.textBlocks.first as? NSTextTableBlock else { return }
            guard block.table.numberOfColumns <= 4, block.startingRow < 7 else {
                dense = true
                stop.pointee = true
                return
            }
            cells.append((style, block, range))
        }
        guard !dense, let first = cells.first?.1, let table = first.table.copy() as? NSTextTable else { return }
        let columns = max(1, table.numberOfColumns)
        let size = CGFloat(snapshot.typography.fontSize)
        let headingFont = NSFont.monospacedDigitSystemFont(ofSize: max(12, 0.9 * size), weight: .semibold)
        let bodyFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        let tableWidth = width - 2 * sideInset
        let padding: CGFloat = tableWidth / CGFloat(columns) < 100 ? 3 : 5
        let available = tableWidth - 2 - 2 * padding * CGFloat(columns)
        let average = floor(available / CGFloat(columns))
        var widths = [CGFloat](repeating: average, count: columns)
        if average < 7 * size {
            // Reserve room for intact words before sharing spare width. A single
            // very long identifier must not squeeze every other column.
            var minimums = [CGFloat](repeating: floor(average * 0.6), count: columns)
            let string = text.string as NSString
            for (_, block, range) in cells {
                let font = block.startingRow == 0 ? headingFont : bodyFont
                let column = block.startingColumn
                let sample = string.substring(with: NSRange(location: range.location, length: min(192, range.length)))
                for word in sample.split(whereSeparator: \.isWhitespace) {
                    let length = ceil((String(word) as NSString).size(withAttributes: [.font: font]).width) + 2
                    minimums[column] = max(minimums[column], min(length, average * 1.5))
                }
            }
            let total = minimums.reduce(0, +)
            let extra = max(0, available - total) / CGFloat(columns)
            widths = minimums.map { floor($0 * min(1, available / total) + extra) }
        }
        // AppKit collapses margins on individual cells. The table owns the prose inset.
        table.setWidth(sideInset, type: .absoluteValueType, for: .margin, edge: .minX)
        table.setWidth(sideInset, type: .absoluteValueType, for: .margin, edge: .maxX)
        for (original, block, range) in cells {
            guard let style = original.mutableCopy() as? NSMutableParagraphStyle else { continue }
            let cell = NSTextTableBlock(table: table, startingRow: block.startingRow, rowSpan: block.rowSpan,
                                        startingColumn: block.startingColumn, columnSpan: block.columnSpan)
            let header = cell.startingRow == 0
            cell.setContentWidth(widths[cell.startingColumn], type: .absoluteValueType)
            cell.setWidth(header ? 1.25 : 0.75, type: .absoluteValueType, for: .border, edge: .maxY)
            cell.setWidth(5, type: .absoluteValueType, for: .padding)
            for edge in [NSRectEdge.minX, .maxX] {
                cell.setWidth(padding, type: .absoluteValueType, for: .padding, edge: edge)
            }
            cell.setBorderColor(snapshot.colors.tableBorder.nsColor)
            cell.backgroundColor = .clear
            style.textBlocks = [cell]
            let font = header ? headingFont : bodyFont
            text.addAttributes([.paragraphStyle: style, .font: font,
                                .foregroundColor: header ? snapshot.colors.mutedText.nsColor : snapshot.colors.text.nsColor],
                               range: range)
        }
    }

    private static func styleHeader(
        _ attr: NSMutableAttributedString,
        level: Int,
        isFirstBlock: Bool,
        snapshot: ResolvedThemeSnapshot
    ) {
        let fullRange = NSRange(location: 0, length: attr.length)
        guard fullRange.length > 0 else { return }

        let colors = snapshot.colors
        let baseSize = CGFloat(snapshot.typography.fontSize)
        let lineMultiple = CGFloat(snapshot.typography.lineSpacingMultiple)

        let headingColor: NSColor
        if snapshot.useExtendedPalette {
            switch level {
            case 1: headingColor = colors.heading1.nsColor
            case 2: headingColor = colors.heading2.nsColor
            default: headingColor = colors.heading3.nsColor
            }
        } else {
            headingColor = colors.text.nsColor
        }

        // Apply heading foreground while preserving links and inline code styling.
        attr.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            if attrs[.link] == nil && attrs[.backgroundColor] == nil {
                attr.addAttribute(.foregroundColor, value: headingColor, range: range)
            }
        }

        // Scale H4-H6 cleanly (MarkdownKit uses header3 token for levels >= 3).
        if level >= 4 {
            let targetSize: CGFloat
            switch level {
            case 4: targetSize = baseSize * 1.12
            case 5: targetSize = baseSize * 1.04
            default: targetSize = baseSize * 0.96
            }
            let headingFont = snapshot.typography.typeface.nsFont(size: targetSize, weight: .semibold)
            let inlineCodeSize = max(11, targetSize * 0.92)

            attr.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
                guard let existingFont = attrs[.font] as? NSFont else {
                    attr.addAttribute(.font, value: headingFont, range: range)
                    return
                }
                if attrs[.backgroundColor] != nil {
                    let mono = NSFont.monospacedSystemFont(ofSize: inlineCodeSize, weight: .regular)
                    attr.addAttribute(.font, value: mono, range: range)
                } else {
                    var adjusted = headingFont
                    if existingFont.fontDescriptor.symbolicTraits.contains(.italic) {
                        adjusted = NSFontManager.shared.convert(adjusted, toHaveTrait: .italicFontMask)
                    }
                    attr.addAttribute(.font, value: adjusted, range: range)
                }
            }
        }

        let spacingBefore: CGFloat
        let spacingAfter: CGFloat
        switch level {
        case 1:
            spacingBefore = isFirstBlock ? 0 : baseSize * 1.15
            spacingAfter = baseSize * 0.55
        case 2:
            spacingBefore = isFirstBlock ? 0 : baseSize * 0.95
            spacingAfter = baseSize * 0.45
        case 3:
            spacingBefore = isFirstBlock ? 0 : baseSize * 0.78
            spacingAfter = baseSize * 0.38
        default:
            spacingBefore = isFirstBlock ? 0 : baseSize * 0.62
            spacingAfter = baseSize * 0.32
        }

        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = max(1.15, lineMultiple * 0.86)
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        style.lineBreakMode = .byWordWrapping
        attr.addAttribute(.paragraphStyle, value: style, range: fullRange)
    }

    private static func styleCodeBlock(
        _ attr: NSMutableAttributedString,
        language: String?,
        mkTheme: MarkdownKit.Theme,
        snapshot: ResolvedThemeSnapshot
    ) {
        let colors = snapshot.colors
        let baseSize = CGFloat(snapshot.typography.fontSize)
        let lineMultiple = CGFloat(snapshot.typography.lineSpacingMultiple)
        let codeFont = mkTheme.typography.codeBlock.font

        // Determine if MarkdownKit prepended an uppercased language label line.
        let trimmedLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let expectedLabelPrefix = trimmedLanguage.isEmpty ? nil : (trimmedLanguage.uppercased() + "\n")
        let labelLength: Int
        if let expectedLabelPrefix, attr.string.hasPrefix(expectedLabelPrefix) {
            labelLength = (expectedLabelPrefix as NSString).length
        } else {
            labelLength = 0
        }

        // Trim a single redundant trailing newline from fenced code blocks for crisp card bounds.
        if attr.length > labelLength + 1 && attr.string.hasSuffix("\n") {
            attr.deleteCharacters(in: NSRange(location: attr.length - 1, length: 1))
        }

        let fullRange = NSRange(location: 0, length: attr.length)
        guard fullRange.length > 0 else { return }

        if labelLength > 0 && labelLength <= attr.length {
            let labelRange = NSRange(location: 0, length: labelLength)
            // MarkdownKit supplies the language label's own semibold font.
            attr.addAttribute(.foregroundColor, value: colors.mutedText.nsColor, range: labelRange)
        }

        let codeRange = NSRange(location: labelLength, length: max(0, attr.length - labelLength))
        if codeRange.length > 0 {
            // Plain code and Mermaid already have the theme font. A syntax highlighter
            // can substitute another font. Normalize it once, outside color enumeration.
            var fontRange = NSRange()
            let existingFont = attr.attribute(
                .font, at: codeRange.location, longestEffectiveRange: &fontRange, in: codeRange
            ) as? NSFont
            if existingFont != codeFont || fontRange != codeRange {
                attr.addAttribute(.font, value: codeFont, range: codeRange)
            }

            let resolvedTextColor = colors.text.nsColor
            let codeTextColor = colors.codeText.nsColor
            if !colorsApproximatelyEqual(codeTextColor, resolvedTextColor) {
                attr.enumerateAttribute(.foregroundColor, in: codeRange) { value, range, _ in
                    if let fg = value as? NSColor, colorsApproximatelyEqual(fg, resolvedTextColor) {
                        attr.addAttribute(.foregroundColor, value: codeTextColor, range: range)
                    }
                }
            }
        }

        // Apply code block indentation and line height per paragraph so interior lines stay compact.
        let nsString = attr.string as NSString
        var cursor = 0
        while cursor < nsString.length {
            let paraRange = nsString.paragraphRange(for: NSRange(location: cursor, length: 0))
            let isFirst = paraRange.location == 0
            let isLabel = labelLength > 0 && paraRange.location == 0 && NSMaxRange(paraRange) == labelLength
            let isLast = NSMaxRange(paraRange) >= nsString.length

            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = 14
            style.headIndent = 14
            style.tailIndent = -14
            style.lineBreakMode = .byWordWrapping
            style.lineHeightMultiple = isLabel ? 1.0 : max(1.25, lineMultiple * 0.9)
            style.paragraphSpacingBefore = isFirst ? 8 : 0
            if isLabel {
                style.paragraphSpacing = mkTheme.codeBlock.labelParagraphSpacing
            } else if isLast {
                style.paragraphSpacing = baseSize * 0.72
            } else {
                style.paragraphSpacing = 0
            }

            attr.addAttribute(.paragraphStyle, value: style, range: paraRange)
            cursor = NSMaxRange(paraRange)
        }
    }

    private static func appendMermaidPlaceholderSpacer(
        to attr: NSMutableAttributedString,
        estimatedTotalHeight: CGFloat,
        contentWidth: CGFloat,
        mkTheme: MarkdownKit.Theme,
        snapshot: ResolvedThemeSnapshot
    ) {
        let codeFont = mkTheme.typography.codeBlock.font
        var trailingNewlineAttrs: [NSAttributedString.Key: Any] = [.font: codeFont]
        if attr.length > 0 {
            let lastRange = (attr.string as NSString).paragraphRange(for: NSRange(location: attr.length - 1, length: 0))
            if let mutable = (attr.attribute(.paragraphStyle, at: lastRange.location, effectiveRange: nil) as? NSParagraphStyle)?
                .mutableCopy() as? NSMutableParagraphStyle {
                mutable.paragraphSpacing = 0
                attr.addAttribute(.paragraphStyle, value: mutable, range: lastRange)
                trailingNewlineAttrs[.paragraphStyle] = mutable
            }
        }
        let lines = max(1, attr.string.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
        let lineH = max(14, ceil((codeFont.ascender - codeFont.descender + codeFont.leading) * max(1.25, CGFloat(snapshot.typography.lineSpacingMultiple) * 0.9)))
        let spacerStyle = NSMutableParagraphStyle()
        spacerStyle.paragraphSpacing = CGFloat(snapshot.typography.fontSize) * 0.72
        let tinyFont = NSFont.systemFont(ofSize: 0.1)
        let spacerH = estimatedTotalHeight > 0 ? max(0, ceil(estimatedTotalHeight - (CGFloat(lines) * lineH + 12))) : 0
        // TextKit 1 measures the line fragment independently of an image-less
        // attachment's bounds. Keep the space in the attachment paragraph only.
        spacerStyle.minimumLineHeight = spacerH
        let reservedSize = spacerH > 0 ? CGSize(width: max(120, contentWidth), height: spacerH) : .zero
        let spacer = NSMutableAttributedString(string: "\n", attributes: trailingNewlineAttrs)
        let run = NSMutableAttributedString(attachment: MermaidPlaceholderAttachment(reservedSize: reservedSize))
        run.addAttributes([.paragraphStyle: spacerStyle, .font: tinyFont], range: NSRange(location: 0, length: run.length))
        spacer.append(run)
        attr.append(spacer)
    }

    private static func styleBlockQuote(
        _ attr: NSMutableAttributedString,
        snapshot: ResolvedThemeSnapshot,
        mkTheme: MarkdownKit.Theme
    ) {
        let fullRange = NSRange(location: 0, length: attr.length)
        guard fullRange.length > 0 else { return }

        let colors = snapshot.colors
        let barColor = snapshot.useExtendedPalette ? colors.blockquoteBar.nsColor : colors.accent.nsColor
        let quoteTextColor = snapshot.useExtendedPalette ? colors.blockquoteText.nsColor : colors.mutedText.nsColor
        let barString = mkTheme.blockQuote.barCharacter

        // Ensure body text inside nested blockquote elements also uses blockquote text color.
        attr.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            guard attrs[.link] == nil, attrs[.backgroundColor] == nil else { return }
            if let fg = attrs[.foregroundColor] as? NSColor,
               colorsApproximatelyEqual(fg, colors.text.nsColor) {
                attr.addAttribute(.foregroundColor, value: quoteTextColor, range: range)
            }
        }

        // Re-apply blockquote bar color on every leading bar marker.
        if !barString.isEmpty {
            let nsString = attr.string as NSString
            var searchStart = 0
            while searchStart < nsString.length {
                let found = nsString.range(
                    of: barString,
                    options: [],
                    range: NSRange(location: searchStart, length: nsString.length - searchStart)
                )
                guard found.location != NSNotFound else { break }
                if found.location == 0 || nsString.character(at: found.location - 1) == 0x0A {
                    attr.addAttribute(.foregroundColor, value: barColor, range: found)
                }
                searchStart = NSMaxRange(found)
            }
        }
    }

    private static func tintListMarkers(in attr: NSMutableAttributedString, color: NSColor) {
        let fullRange = NSRange(location: 0, length: attr.length)
        guard fullRange.length > 0 else { return }

        let matches = listMarkerRegex.matches(in: attr.string, options: [], range: fullRange)
        for match in matches {
            let markerRange = match.range(at: 1)
            if markerRange.location != NSNotFound && markerRange.length > 0 {
                attr.addAttribute(.foregroundColor, value: color, range: markerRange)
            }
        }
    }

    private static func styleThematicBreak(
        _ attr: NSMutableAttributedString,
        snapshot: ResolvedThemeSnapshot
    ) {
        let fullRange = NSRange(location: 0, length: attr.length)
        guard fullRange.length > 0 else { return }

        let baseSize = CGFloat(snapshot.typography.fontSize)
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = baseSize * 0.45
        style.paragraphSpacing = baseSize * 0.72
        style.lineBreakMode = .byClipping

        attr.addAttributes([
            .foregroundColor: snapshot.colors.border.nsColor,
            .paragraphStyle: style
        ], range: fullRange)
    }

    /// MarkdownKit flattens AppKit table cells to plain text. Map hashes
    /// by ordinal across *all* leaves, including escaped examples and code.
    /// Never infer actions from the flattened display alone.
    private static func restoreTableTags(in text: NSMutableAttributedString, from table: MarkdownNode) {
        guard text.string.utf8.contains(35) else { return }
        var ordinal = 0
        var links: [(Int, String)] = []
        func visit(_ node: MarkdownNode) {
            if let link = node as? LinkNode, let href = link.destination, TagLink.decode(href) != nil {
                links.append((ordinal, href))
            }
            if let value = (node as? TextNode)?.text ?? (node as? InlineCodeNode)?.code ?? (node as? MathNode)?.equation {
                ordinal += value.utf8.count { $0 == 35 }
            } else {
                for child in node.children { visit(child) }
            }
        }
        visit(table)
        let offsets = text.string.utf16.enumerated().compactMap { $0.element == 35 ? $0.offset : nil }
        guard offsets.count == ordinal else { return }
        for (index, href) in links {
            guard offsets.indices.contains(index), let tag = TagLink.decode(href), let url = URL(string: href) else { continue }
            let range = NSRange(location: offsets[index], length: 1 + tag.utf16.count)
            guard NSMaxRange(range) <= text.length, (text.string as NSString).substring(with: range) == "#" + tag else { continue }
            text.addAttribute(.link, value: url, range: range)
        }
    }

    /// Treat even authored tokens as untrusted. Only expose the validated original
    /// URL to TextKit, so clicking uses the same route as a system open event.
    static func noteURL(from token: String) -> URL? {
        guard let url = ReaderNoteToken.candidate(from: token), NoteLink(url) != nil else { return nil }
        return url
    }

    private static func enforceLinkStyling(
        in attr: NSMutableAttributedString,
        linkColor: NSColor
    ) {
        let fullRange = NSRange(location: 0, length: attr.length)
        guard fullRange.length > 0 else { return }

        attr.enumerateAttribute(.link, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            if let href = (value as? URL)?.absoluteString, href.hasPrefix(ReaderNoteToken.prefix) {
                guard let url = noteURL(from: href) else {
                    attr.removeAttribute(.link, range: range)
                    return
                }
                attr.addAttribute(.link, value: url, range: range)
            }
            attr.addAttributes([
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .foregroundColor: linkColor
            ], range: range)
        }
    }

    private static func applyMinimumTopSpacing(
        _ spacing: CGFloat,
        toFirstParagraphOf attr: NSMutableAttributedString
    ) {
        guard attr.length > 0 else { return }
        let nsString = attr.string as NSString
        let firstParaRange = nsString.paragraphRange(for: NSRange(location: 0, length: 0))
        let existing = (attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        if let existing, !existing.textBlocks.isEmpty {
            return
        }
        let mutableStyle = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        if mutableStyle.paragraphSpacingBefore < spacing {
            mutableStyle.paragraphSpacingBefore = spacing
            attr.addAttribute(.paragraphStyle, value: mutableStyle, range: firstParaRange)
        }
    }

    private static func makeBlockSeparator(matchingEndOf fullText: NSAttributedString) -> NSAttributedString {
        guard fullText.length > 0 else {
            return NSAttributedString(string: "\n")
        }
        let lastIndex = fullText.length - 1
        var attrs: [NSAttributedString.Key: Any] = [:]
        if let font = fullText.attribute(.font, at: lastIndex, effectiveRange: nil) {
            attrs[.font] = font
        }
        if let style = fullText.attribute(.paragraphStyle, at: lastIndex, effectiveRange: nil) as? NSParagraphStyle,
           style.textBlocks.isEmpty {
            attrs[.paragraphStyle] = style
        }
        return NSAttributedString(string: "\n", attributes: attrs)
    }

    private static func makeTableSpacer(baseSize: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = baseSize * 0.45
        style.paragraphSpacingBefore = 0
        style.textBlocks = []
        return NSAttributedString(
            string: "\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: 4),
                .paragraphStyle: style
            ]
        )
    }

    // MARK: - Outline Matching Helpers

    private static func matchOutlineHeading(
        for header: HeaderNode,
        in outline: [OutlineHeading],
        cursor: inout Int
    ) -> OutlineHeading {
        let rawTitle = DocumentLoader.flattenPlainText(header).trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = rawTitle.isEmpty ? "Untitled Heading" : rawTitle

        if cursor < outline.count {
            if let exactIndex = outline[cursor...].firstIndex(where: {
                $0.level == header.level && $0.title == displayTitle
            }) {
                cursor = exactIndex + 1
                return outline[exactIndex]
            }
            if let levelIndex = outline[cursor...].firstIndex(where: { $0.level == header.level }) {
                cursor = levelIndex + 1
                return outline[levelIndex]
            }
        }

        let fallbackIndex = cursor
        cursor += 1
        return OutlineHeading(
            index: fallbackIndex,
            level: header.level,
            title: displayTitle,
            slug: OutlineHeading.makeSlug(from: displayTitle),
            headingPath: [displayTitle]
        )
    }

    private static func collectNestedHeaders(in node: MarkdownNode) -> [HeaderNode] {
        var found: [HeaderNode] = []
        func walk(_ current: MarkdownNode) {
            for child in current.children {
                if let header = child as? HeaderNode {
                    found.append(header)
                }
                walk(child)
            }
        }
        walk(node)
        return found
    }

    private static func locateNestedHeadingRange(
        title: String,
        in blockAttr: NSAttributedString,
        blockStart: Int
    ) -> NSRange? {
        guard !title.isEmpty, blockAttr.length > 0 else { return nil }
        let nsString = blockAttr.string as NSString
        let found = nsString.range(of: title, options: [.caseInsensitive])
        guard found.location != NSNotFound else { return nil }
        return NSRange(location: blockStart + found.location, length: found.length)
    }

    /// Collapses whitespace and keeps the first 140 characters. Stops reading a
    /// long block once later text can no longer change them.
    static func makePlainTextSnippet(from text: String) -> String {
        var result = ""
        var count = 0
        var pendingSpace = false
        // Counting characters walks the whole result. Double the interval so
        // long runs of combining marks stay linear.
        var nextCheck = 160
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                pendingSpace = count > 0
                continue
            }
            if pendingSpace {
                result.unicodeScalars.append(" ")
                count += 1
                pendingSpace = false
            }
            result.unicodeScalars.append(scalar)
            count += 1
            // One spare character proves that the last one kept is complete.
            if count >= nextCheck {
                if result.count > 141 { break }
                nextCheck = count * 2
            }
        }
        return result.count <= 140 ? result : String(result.prefix(140))
    }

    // MARK: - Color Helpers

    private static func blend(_ base: NSColor, with other: NSColor, fraction: CGFloat) -> NSColor {
        let srgbBase = base.usingColorSpace(.sRGB) ?? base
        let srgbOther = other.usingColorSpace(.sRGB) ?? other
        return srgbBase.blended(withFraction: min(max(0, fraction), 1), of: srgbOther) ?? srgbBase
    }

    private static func colorsApproximatelyEqual(_ lhs: NSColor, _ rhs: NSColor) -> Bool {
        guard let a = lhs.usingColorSpace(.sRGB), let b = rhs.usingColorSpace(.sRGB) else {
            return lhs == rhs
        }
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        a.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        b.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        let epsilon: CGFloat = 0.005
        return abs(ar - br) <= epsilon
            && abs(ag - bg) <= epsilon
            && abs(ab - bb) <= epsilon
            && abs(aa - ba) <= epsilon
    }
}
