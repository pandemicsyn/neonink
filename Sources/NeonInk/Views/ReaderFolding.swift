import AppKit
import NeonInkCore
import NeonInkRendering

extension SelectableReaderView.Coordinator {
    func applyRepresentableUpdate(_ view: SelectableReaderView) {
        applyingRepresentable = true
        defer { applyingRepresentable = false }
        applyViewUpdate(view)
    }

    func releaseReader() {
        pendingOpen.removeAll()
        guard let state = parent.foldState, state.mountedReader === self else { return }
        state.mountedReader = nil
        DispatchQueue.main.async { [weak state, weak self] in
            guard let state, state.mountedReader == nil, state.reader === self else { return }
            state.reader = nil
        }
    }

    func reveal(_ target: NSRange) {
        guard !appliedClosed.isEmpty, let state = parent.foldState else { return }
        let ids = projection.controls.compactMap { control -> MarkdownFoldID? in
            let body = control.fold.body
            let hit = target.length == 0 ? NSLocationInRange(target.location, body) : NSIntersectionRange(target, body).length > 0
            return hit && appliedClosed.contains(control.id) ? control.id : nil
        }
        guard !ids.isEmpty else { return }
        openForDisplay(ids, state: state)
        applyViewUpdate(parent)
    }

    func openForDisplay(_ ids: [MarkdownFoldID], state: MarkdownFoldState) {
        guard !ids.isEmpty else { return }
        if applyingRepresentable {
            // Use the new projection now, but publish observable state only
            // after SwiftUI finishes updating this particular reader.
            pendingOpen.formUnion(ids)
            let document = parent.documentID, revision = parent.sourceRevision
            DispatchQueue.main.async { [weak self, weak state] in
                guard let self, let state, state.mountedReader === self,
                      state.documentID == document, self.parent.documentID == document,
                      self.parent.sourceRevision == revision, !self.pendingOpen.isEmpty else { return }
                self.publishPendingOpen(state)
            }
        } else {
            state.open(Set(ids))
        }
    }

    private func publishPendingOpen(_ state: MarkdownFoldState) {
        guard !pendingOpen.isEmpty else { return }
        let open = pendingOpen
        pendingOpen.removeAll()
        state.open(open)
    }

    enum FoldAction { case current, all, none }

    func performFold(_ action: FoldAction) {
        guard let state = parent.foldState, let textView, !textView.researchCovered, !projection.controls.isEmpty else { return }
        publishPendingOpen(state)
        switch action {
        case .all: state.foldAll()
        case .none: state.unfoldAll()
        case .current:
            guard let control = currentControl(in: textView) else { return }
            toggle(control)
            return
        }
        applyViewUpdate(parent)
        schedulePositionReport()
    }

    private func currentControl(in textView: NeonInkTextView) -> ReaderProjection.Control? {
        if let lastToggle, textView.foldButtons[lastToggle] != nil,
           let control = projection.controls.first(where: { $0.id == lastToggle }) { return control }
        let selection = textView.selectedRange()
        let offset = projection.full(selection.length > 0 || selection.location > 0 ? selection.location : visibleCharacters().location)
        return projection.controls.last(where: {
            $0.fold.label.location <= offset && NSMaxRange($0.fold.body) > offset
        }) ?? projection.controls.first(where: { textView.foldButtons[$0.id] != nil })
    }

    func updateCurrentFoldCommand() {
        guard let state = parent.foldState, !pendingCommandUpdate else { return }
        pendingCommandUpdate = true
        DispatchQueue.main.async { [weak self, weak state] in
            guard let self else { return }
            pendingCommandUpdate = false
            guard let state, state.mountedReader === self, let textView else { return }
            let available = !textView.foldButtons.isEmpty || currentControl(in: textView) != nil
            if state.readerCanToggle != available { state.readerCanToggle = available }
        }
    }

    @objc private func toggleButton(_ sender: NSButton) {
        guard let control = projection.controls.first(where: { textView?.foldButtons[$0.id] === sender }) else { return }
        toggle(control)
    }

    func toggle(_ control: ReaderProjection.Control) {
        guard let textView, !textView.researchCovered, let state = parent.foldState, let scrollView else { return }
        let offset = control.fold.label.location
        guard let oldY = lineY(offset) else { return }
        let before = oldY - textView.visibleRect.minY
        publishPendingOpen(state)
        state.toggle(control.id)
        applyViewUpdate(parent)
        guard let newY = lineY(offset) else { return }
        let y = newY - before
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), max(0, textView.frame.height - scrollView.contentSize.height))))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateFoldButtons()
        lastToggle = control.id
    }

    func lineY(_ full: Int) -> CGFloat? {
        guard let textView, let layoutManager else { return nil }
        let location = projection.displayed(full)
        guard location >= 0, location < (textView.textStorage?.length ?? 0) else { return nil }
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: location, length: 1))
        let glyph = layoutManager.glyphIndexForCharacter(at: location)
        return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + textView.textContainerOrigin.y
    }

    func visibleCharacters() -> NSRange {
        guard let textView, let layoutManager, let container = textView.textContainer else { return NSRange() }
        let rect = textView.visibleRect.offsetBy(dx: -textView.textContainerOrigin.x, dy: -textView.textContainerOrigin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: container)
        return layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    /// The drawn width of part of one line. AppKit’s bounding box leaves extra
    /// room around right-to-left text, which would separate it from its arrow.
    func edges(of glyphs: NSRange) -> ClosedRange<CGFloat>? {
        guard let layoutManager, let storage = layoutManager.textStorage else { return nil }
        var result: ClosedRange<CGFloat>?
        for glyph in glyphs.location..<NSMaxRange(glyphs) {
            let property = layoutManager.propertyForGlyph(at: glyph)
            guard !property.contains(.null), !property.contains(.controlCharacter) else { continue }
            let character = layoutManager.characterIndexForGlyph(at: glyph)
            guard character < storage.length else { continue }
            let width: CGFloat
            if storage.attribute(.attachment, at: character, effectiveRange: nil) != nil {
                width = max(0, layoutManager.attachmentSize(forGlyphAt: glyph).width)
            } else if let font = storage.attribute(.font, at: character, effectiveRange: nil) as? NSFont {
                width = font.advancement(forCGGlyph: layoutManager.cgGlyph(at: glyph)).width
            } else { continue }
            let x = layoutManager.location(forGlyphAt: glyph).x
            result = min(result?.lowerBound ?? x, x)...max(result?.upperBound ?? x, x + width)
        }
        let start = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil).minX
        return result.map { $0.lowerBound + start...$0.upperBound + start }
    }

    /// Mount only visible controls. Looking up every glyph would defeat lazy layout.
    func updateFoldButtons(scrolling: Bool = false) {
        guard !refreshingButtons, !isApplyingTextStorageUpdate else { return }
        updateArrival()
        guard let textView, let layoutManager,
              !projection.controls.isEmpty || !textView.foldButtons.isEmpty else { return }
        refreshingButtons = true
        defer { refreshingButtons = false }
        let visible = visibleCharacters()
        var mounted = Set<MarkdownFoldID>()
        var low = 0, high = buttonLocations.count
        while low < high {
            let mid = (low + high) / 2
            if buttonLocations[mid].range.location < visible.location { low = mid + 1 }
            else { high = mid }
        }
        for (control, range) in buttonLocations[low...] {
            guard range.location < NSMaxRange(visible) else { break }
            guard let storage = textView.textStorage, NSMaxRange(range) <= storage.length else { continue }
            let glyph = layoutManager.glyphIndexForCharacter(at: range.location)
            var line = NSRange()
            let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
            // Logical glyph zero can be the rightmost glyph. Measure the
            // actual run (including list markers), excluding line terminators.
            var level: UInt8 = 0
            _ = layoutManager.getGlyphs(in: NSRange(location: glyph, length: 1), glyphs: nil, properties: nil, characterIndexes: nil, bidiLevels: &level)
            // Leading digits are level 2 in a right-to-left line. Only a
            // left-to-right line starts at level 0.
            let rtl = level > 0
            var edge = rect.minX + layoutManager.location(forGlyphAt: line.location).x
            if rtl, let container = textView.textContainer {
                while line.length > 1, layoutManager.propertyForGlyph(at: NSMaxRange(line) - 1).contains(.controlCharacter) { line.length -= 1 }
                edge = edges(of: line)?.upperBound ?? layoutManager.boundingRect(forGlyphRange: line, in: container).maxX
            }
            let button = textView.foldButtons[control.id] ?? NSButton()
            let closed = appliedClosed.contains(control.id)
            let isNew = button.superview == nil
            if isNew {
                button.isBordered = false
                button.imagePosition = .imageOnly
                button.target = self
                button.action = #selector(toggleButton(_:))
                textView.addSubview(button)
                textView.foldButtons[control.id] = button
            }
            // Scrolling can change geometry as lazy layout resolves. Only new
            // buttons need their symbol, tooltip and accessibility state installed.
            if !scrolling || isNew {
                let raw = UTF16TextUtilities.safeSubstring(in: storage.mutableString, range: NSRange(location: range.location, length: min(100, range.length)))
                let clean = raw.replacingOccurrences(of: "\u{fffc}", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let label = clean.isEmpty ? (control.fold.kind == .listItem ? "list item" : "section") : clean
                button.image = NSImage(systemSymbolName: FoldButton.symbol(collapsed: closed, rtl: rtl), accessibilityDescription: nil)
                button.contentTintColor = closed ? currentThemeColors.accent.nsColor : currentThemeColors.mutedText.nsColor
                button.toolTip = closed ? "Unfold \(label)" : "Fold \(label)"
                button.setAccessibilityLabel(button.toolTip)
                button.setAccessibilityExpanded(!closed)
            }
            // Extra line spacing sits above the letters, so center on the capitals.
            let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
            let middle = font.map { rect.minY + layoutManager.location(forGlyphAt: glyph).y - $0.capHeight / 2 } ?? rect.midY
            let size = NSSize(width: 22, height: 28)
            let frame = NSRect(x: max(0, textView.textContainerOrigin.x + edge + (rtl ? 4 : -size.width - 4)),
                               y: textView.textContainerOrigin.y + round(middle - size.height / 2), width: size.width, height: size.height)
            if button.frame != frame { button.frame = frame }
            mounted.insert(control.id)
        }
        for id in textView.foldButtons.keys where !mounted.contains(id) {
            textView.foldButtons.removeValue(forKey: id)?.removeFromSuperview()
        }
        updateCurrentFoldCommand()
    }
}
