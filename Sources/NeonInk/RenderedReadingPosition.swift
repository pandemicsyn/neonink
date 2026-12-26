import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkRendering

extension RenderedMarkdownDocument {
    func matchesViewport(_ anchor: ReadingAnchor, revision: String?) -> Bool {
        guard anchor.coordinateSpace == nil, let viewport = anchor.viewport else { return false }
        return viewport.revision == revision && viewport.length == attributedString.length
            && (0..<viewport.length).contains(anchor.characterOffset)
    }

    @MainActor
    func readingPosition(for anchor: ReadingAnchor, revision: String?, source: String?) -> (offset: Int, exact: Bool) {
        if anchor.coordinateSpace == .editor, let source {
            // The editor saves LF-normalized source offsets, even when a draft has no saved snippet.
            let normalized = EditorSourceNormalizer.normalizeToLF(source)
            let snapshot = AnchorDocumentSnapshot.markdownSource(normalized)
            let offset = EditorSourceChange.nearest(anchor.snippet, in: normalized as NSString, to: anchor.characterOffset)
                ?? anchor.characterOffset
            let context = ReadingAnchorRemapper.captureContext(atUTF16Offset: offset, scrollFraction: anchor.scrollFraction, in: snapshot)
            return (ReadingAnchorRemapper.remap(context: context, from: snapshot, to: .renderedMarkdown(self)).utf16Offset, false)
        }
        if matchesViewport(anchor, revision: revision) {
            return (anchor.characterOffset, true)
        }
        return (resolveCharacterOffset(for: anchor), false)
    }
}

extension AnchorDocumentSnapshot {
    func sourceOffset(for anchor: ReadingAnchor, rendered: RenderedMarkdownDocument?, revision: String?) -> Int {
        if anchor.coordinateSpace == .editor {
            return ReadingAnchorRemapper.remap(anchor: anchor, to: self).utf16Offset
        }
        if let rendered, rendered.matchesViewport(anchor, revision: revision) {
            return ReadingAnchorRemapper.remap(anchor: anchor, from: .renderedMarkdown(rendered), to: self).utf16Offset
        }
        // Without a matching render, the old character offset is in a different coordinate space.
        var estimate = anchor
        estimate.characterOffset = Int((Double(max(0, utf16Length - 1)) * anchor.scrollFraction).rounded())
        return ReadingAnchorRemapper.remap(anchor: estimate, to: self).utf16Offset
    }
}
