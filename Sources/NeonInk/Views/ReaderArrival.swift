import AppKit
import NeonInkCore
import NeonInkRendering

/// The heading a link or the outline just opened in Read.
struct ReaderArrival {
    let heading: String
    let documentID: DocumentID?
    let revision: String?
    let cue: SectionArrivalCue
    var seen = false
}

private extension NSAttributedString.Key {
    /// The heading’s own style while space is reserved below it.
    static let arrivalOriginalStyle = NSAttributedString.Key("NeonInkArrivalOriginalStyle")
}

extension SelectableReaderView.Coordinator {
    func arrive(at heading: String) {
        endArrival()
        guard let textView, !parent.isSourceMode else { return }
        let cue = SectionArrivalCue(in: textView)
        cue.onDismiss = { [weak self] in self?.updateFoldButtons() }
        arrival = ReaderArrival(heading: heading, documentID: parent.documentID, revision: parent.sourceRevision, cue: cue)
    }

    func endArrival() {
        guard let arrival else { return }
        self.arrival = nil
        arrival.cue.remove()
        releaseReservedSpace()
    }

    /// Runs once the heading is in place, so Return can open a folded section.
    func finishArrival() {
        guard arrival != nil else { return }
        updateFoldButtons()
        arrival?.cue.offerNextStep()
    }

    func updateArrival() {
        guard let arrival else { return }
        guard let textView, let layoutManager, let container = textView.textContainer, let storage = textView.textStorage,
              !parent.isSourceMode, arrival.documentID == parent.documentID, arrival.revision == parent.sourceRevision,
              let heading = parent.effectiveRenderedDocument?.headings.first(where: { $0.id == arrival.heading }) else {
            endArrival()
            return
        }
        var range = projection.displayed(heading.range)
        guard range.length > 0 else {
            endArrival()
            return
        }
        guard NSMaxRange(range) <= storage.length else { return }
        while range.length > 1, CharacterSet.newlines.contains(UnicodeScalar(storage.mutableString.character(at: NSMaxRange(range) - 1)) ?? " ") {
            range.length -= 1
        }
        guard NSIntersectionRange(range, visibleCharacters()).length > 0 else {
            if arrival.seen { endArrival() }
            return
        }
        self.arrival?.seen = true

        // A list item can start with a heading. Prefer the heading’s own section.
        let controls = projection.controls.filter { NSIntersectionRange($0.fold.label, heading.range).length > 0 }
        let control = controls.first {
            if case .heading = $0.fold.kind { return true }
            return false
        } ?? controls.first
        let folded = control.map { appliedClosed.contains($0.id) } == true

        func measure() -> SectionArrivalCue.Heading {
            layoutManager.ensureLayout(forCharacterRange: range)
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let origin = textView.textContainerOrigin
            var lines: [NSRect] = []
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, line, _ in
                let part = NSIntersectionRange(line, glyphs)
                guard part.length > 0 else { return }
                let bounds = layoutManager.boundingRect(forGlyphRange: part, in: container)
                let first = layoutManager.characterIndexForGlyph(at: part.location)
                guard let font = storage.attribute(.font, at: first, effectiveRange: nil) as? NSFont, let edges = self.edges(of: part) else {
                    lines.append(bounds.offsetBy(dx: origin.x, dy: origin.y))
                    return
                }
                let baseline = layoutManager.lineFragmentRect(forGlyphAt: part.location, effectiveRange: nil).minY + layoutManager.location(forGlyphAt: part.location).y
                lines.append(SectionArrivalCue.box(baseline: baseline, font: font, x: edges).offsetBy(dx: origin.x, dy: origin.y))
            }
            var level: UInt8 = 0
            _ = layoutManager.getGlyphs(in: NSRange(location: glyphs.location, length: 1), glyphs: nil, properties: nil, characterIndexes: nil, bidiLevels: &level)
            let title = storage.mutableString.substring(with: range).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return .init(lines: lines, column: origin.x...(origin.x + max(0, container.size.width)), rtl: level > 0, title: title)
        }

        var measured = measure()
        let needsSpace = folded && arrival.cue.offersSection && SectionArrivalCue.needsReservedSpace(for: measured)
        if needsSpace != (storage.attribute(.arrivalOriginalStyle, at: range.location, effectiveRange: nil) != nil) {
            releaseReservedSpace()
            if needsSpace { reserveSpace(below: range, in: storage) }
            measured = measure()
        }
        arrival.cue.update(measured, isFolded: folded, colors: currentThemeColors) { [weak self] in
            guard let control else { return }
            self?.toggle(control)
        }
    }

    /// Changes the drawn paragraph only. The rendered document and every offset stay the same.
    private func reserveSpace(below heading: NSRange, in storage: NSTextStorage) {
        let paragraph = storage.mutableString.paragraphRange(for: heading)
        let original = storage.attribute(.paragraphStyle, at: heading.location, effectiveRange: nil) as? NSParagraphStyle ?? .default
        guard let style = original.mutableCopy() as? NSMutableParagraphStyle else { return }
        style.paragraphSpacing += SectionArrivalCue.reservedHeight
        storage.addAttributes([.paragraphStyle: style, .arrivalOriginalStyle: original], range: paragraph)
    }

    private func releaseReservedSpace() {
        guard let storage = textView?.textStorage, storage.length > 0 else { return }
        var reserved: [(NSRange, Any)] = []
        storage.enumerateAttribute(.arrivalOriginalStyle, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let value { reserved.append((range, value)) }
        }
        for (range, style) in reserved {
            storage.addAttribute(.paragraphStyle, value: style, range: range)
            storage.removeAttribute(.arrivalOriginalStyle, range: range)
        }
    }
}
