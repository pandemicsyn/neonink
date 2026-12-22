import NeonInkCore

public extension AnchorDocumentSnapshot {
    /// Creates a snapshot directly from Neon Ink's `RenderedMarkdownDocument` attributed text and ranges.
    static func renderedMarkdown(_ document: RenderedMarkdownDocument) -> AnchorDocumentSnapshot {
        let text = document.attributedString.string
        var pathCounts: [[String]: Int] = [:]
        let headings: [AnchorHeadingEntry] = document.headings.enumerated().map { idx, heading in
            let key = heading.outline.headingPath.map { UTF16TextUtilities.normalizeForMatching($0) }
            let occurrence = pathCounts[key, default: 0]
            pathCounts[key] = occurrence + 1
            return AnchorHeadingEntry(
                index: idx,
                level: heading.outline.level,
                title: heading.outline.title,
                headingPath: heading.outline.headingPath,
                utf16Range: heading.range,
                pathOccurrenceIndex: occurrence
            )
        }
        let blocks: [AnchorBlockEntry] = document.blocks.map { block in
            AnchorBlockEntry(
                index: block.index,
                utf16Range: block.range,
                plainTextSnippet: block.plainTextSnippet
            )
        }
        return AnchorDocumentSnapshot(
            representation: .renderedMarkdown,
            text: text,
            headings: headings,
            blocks: blocks
        )
    }
}

public extension ReadingAnchorRemapper {
    /// Remaps an anchor between two rendered Markdown documents.
    static func remap(
        anchor: ReadingAnchor,
        from prior: RenderedMarkdownDocument,
        to current: RenderedMarkdownDocument
    ) -> AnchorRemapResult {
        remap(
            anchor: anchor,
            from: .renderedMarkdown(prior),
            to: .renderedMarkdown(current)
        )
    }

    /// Remaps a persisted anchor directly onto a rendered Markdown document.
    static func remap(
        anchor: ReadingAnchor,
        to current: RenderedMarkdownDocument
    ) -> AnchorRemapResult {
        remap(anchor: anchor, to: .renderedMarkdown(current))
    }
}
