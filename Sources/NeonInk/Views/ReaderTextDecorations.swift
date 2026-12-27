import AppKit
import NeonInkRendering

/// Geometry is in text container coordinates and computed only for text being drawn.
extension NeonInkLayoutManager {
    func isFindMatch(at index: Int) -> Bool {
        var low = 0, high = findRanges.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(findRanges[mid]) <= index { low = mid + 1 } else { high = mid }
        }
        return low < findRanges.count && NSLocationInRange(index, findRanges[low])
    }

    /// AppKit extends a background across a line break to the edges of the column.
    /// Cover only the matched glyphs, one line at a time.
    func matchRects(for range: NSRange) -> [NSRect] {
        guard let storage = textStorage, let container = textContainers.first,
              range.length > 0, NSMaxRange(range) <= storage.length else { return [] }
        let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let text = storage.mutableString
        var rects: [NSRect] = []
        var next = glyphs.location
        while next < NSMaxRange(glyphs) {
            var lineGlyphs = NSRange()
            let line = lineFragmentRect(forGlyphAt: next, effectiveRange: &lineGlyphs)
            guard NSMaxRange(lineGlyphs) > next else { break }
            next = NSMaxRange(lineGlyphs)

            let lineEnd = NSMaxRange(characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil))
            let part = characterRange(forGlyphRange: NSIntersectionRange(lineGlyphs, glyphs), actualGlyphRange: nil)
            var visible = NSIntersectionRange(part, range)
            let reachesEnd = NSMaxRange(visible) == lineEnd
            visible = text.trimmingEnd(of: visible, in: .newlines)
            guard visible.length > 0 else { continue }
            if reachesEnd {
                let words = text.trimmingEnd(of: visible, in: .whitespacesAndNewlines)
                // Someone can search for a space. Keep that match visible.
                visible = words.length > 0 ? words : NSRange(location: visible.location, length: 1)
            }

            let visibleGlyphs = glyphRange(forCharacterRange: visible, actualCharacterRange: nil)
            guard visibleGlyphs.length > 0 else { continue }
            let baseline = line.minY + location(forGlyphAt: visibleGlyphs.location).y
            var ascent: CGFloat = 0, descent: CGFloat = 0, hasAttachment = false
            storage.enumerateAttributes(in: visible) { attributes, _, _ in
                if attributes[.attachment] != nil { hasAttachment = true }
                guard let font = attributes[.font] as? NSFont else { return }
                ascent = max(ascent, font.ascender)
                descent = max(descent, -font.descender)
            }
            enumerateEnclosingRects(
                forGlyphRange: visibleGlyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                var rect = rect
                if !hasAttachment, ascent + descent > 0 {
                    rect.origin.y = baseline - ascent
                    rect.size.height = ascent + descent
                }
                rects.append(rect.intersection(line))
            }
        }
        return rects
    }

    /// The bar already in the text, extended to the last line of its paragraph.
    /// `tail` overlaps the last point of the bar's own ink to hide the seam without
    /// repainting its antialiased edges. It's empty beside a single line.
    /// A paragraph can run past `visible` in a long note. Stop at the last visible
    /// line there, so drawing never lays out text below the window.
    func quoteRule(forMarker marker: NSRange, visible: NSRange? = nil) -> (full: NSRect, tail: NSRect)? {
        guard let storage = textStorage, NSMaxRange(marker) <= storage.length,
              let font = storage.attribute(.font, at: marker.location, effectiveRange: nil) as? NSFont else { return nil }
        let glyph = glyphIndexForCharacter(at: marker.location)
        var character = cgGlyph(at: glyph)
        let ink = CTFontGetBoundingRectsForGlyphs(font, .default, &character, nil, 1)
        guard ink.width > 0, ink.height > 0 else { return nil }

        let text = storage.mutableString
        let paragraph = text.trimmingEnd(of: text.paragraphRange(for: marker), in: .whitespacesAndNewlines)
        let end = NSMaxRange(paragraph)
        let visibleEnd = visible.map { min(end, NSMaxRange($0)) } ?? end
        // Asking for the glyph count would generate glyphs for the entire note.
        let glyphs = glyphRange(
            forCharacterRange: NSRange(location: marker.location, length: max(1, visibleEnd - marker.location)),
            actualCharacterRange: nil
        )
        guard glyphs.length > 0 else { return nil }
        let last = NSMaxRange(glyphs) - 1
        var lastLine = NSRange()
        let lastRect = lineFragmentRect(forGlyphAt: last, effectiveRange: &lastLine)
        // A redraw can also cover only the start of the final line.
        let continues = NSMaxRange(characterRange(forGlyphRange: lastLine, actualGlyphRange: nil)) < end
        func baseline(_ glyph: Int) -> CGFloat {
            lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + location(forGlyphAt: glyph).y
        }
        let top = baseline(glyph) - ink.maxY
        let left = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minX + location(forGlyphAt: glyph).x + ink.minX
        let bottom = continues ? lastRect.maxY : baseline(last) - ink.minY
        let full = NSRect(x: left, y: top, width: ink.width, height: bottom - top)
        guard full.height > ink.height + 1 else { return (full, .zero) }
        return (full, full.divided(atDistance: ink.height - 1, from: .minYEdge).remainder)
    }

    func drawQuoteRules(in range: NSRange, at origin: NSPoint) {
        guard let storage = textStorage, range.length > 0, NSMaxRange(range) <= storage.length else { return }
        // A redraw can begin on the second line, after the marker.
        let paragraphs = storage.mutableString.paragraphRange(for: range)
        storage.enumerateAttribute(.readerQuoteMarker, in: paragraphs) { value, marker, _ in
            guard value != nil, let rect = quoteRule(forMarker: marker, visible: range)?.tail, !rect.isEmpty,
                  let color = storage.attribute(.foregroundColor, at: marker.location, effectiveRange: nil) as? NSColor else { return }
            color.setFill()
            rect.offsetBy(dx: origin.x, dy: origin.y).fill(using: .sourceOver)
        }
    }
}

private extension NSString {
    func trimmingEnd(of range: NSRange, in set: CharacterSet) -> NSRange {
        var range = range
        while range.length > 0, let scalar = UnicodeScalar(character(at: NSMaxRange(range) - 1)), set.contains(scalar) {
            range.length -= 1
        }
        return range
    }
}
