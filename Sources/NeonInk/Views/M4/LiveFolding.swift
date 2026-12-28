import AppKit
import NeonInkCore
import NeonInkRendering

@MainActor
final class LiveFolding {
    private static func declinedMessage(hasFolds: Bool) -> String {
        "Live can hide up to \(LiveFoldFilter.limit.formatted()) lines. "
            + (hasFolds ? "Your current folds haven’t changed. Read can fold more." : "Nothing was folded. Read can fold more.")
    }

    private static var limitMessage: String {
        "Live can hide up to \(LiveFoldFilter.limit.formatted()) lines, so this note is open here. Read still has your saved folds."
    }

    private weak var view: MarkdownSourceTextView?
    let state: MarkdownFoldState
    let documentID: DocumentID
    private let message: (String) -> Void
    /// Withdraws a limit notice when this editor closes or changes notes.
    var onDetach: (() -> Void)?
    private var arrival: (label: Int, cue: SectionArrivalCue, seen: Bool)?
    var arrivalButton: ShowSectionButton? {
        arrival?.cue.button.superview == nil ? nil : arrival?.cue.button
    }

    private(set) var buttons: [MarkdownFoldID: FoldButton] = [:]
    private var labels: [Int: LiveFoldFilter.Body] = [:]
    private var regions: [LiveFoldFilter.Body] = []
    private var regionsRevision: Int?
    private var scheduled = false
    private var pendingOpen = Set<MarkdownFoldID>()
    private var pendingSync = false
    private var didRestore = false
    private var editObserver: NSObjectProtocol?
    // While reparsing, only visible control offsets need to follow edits.
    private var visibleLabels: [Int: MarkdownFoldID] = [:]
    private var trackingEdits = false
    private var replacing = false
    private var scrollObserver: NSObjectProtocol?

    init(view: MarkdownSourceTextView, state: MarkdownFoldState, documentID: DocumentID, message: @escaping (String) -> Void) {
        self.view = view
        self.state = state
        self.documentID = documentID
        self.message = message
        editObserver = NotificationCenter.default.addObserver(forName: NSTextStorage.willProcessEditingNotification, object: view.textStorage, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.shiftLabels() }
        }
        if let clip = view.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule() }
            }
        }
    }

    isolated deinit {
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        if let editObserver { NotificationCenter.default.removeObserver(editObserver) }
    }

    private func shiftLabels() {
        guard !replacing, let storage = view?.textStorage, storage.editedMask.contains(.editedCharacters) else { return }
        didRestore = true
        endArrival()
        let edit = storage.editedRange
        let delta = storage.changeInLength
        let oldEnd = NSMaxRange(edit) - delta
        let paragraph = storage.mutableString.paragraphRange(for: NSRange(location: edit.location, length: 0))
        var shifted: [Int: MarkdownFoldID] = [:]
        for (offset, id) in visibleLabels {
            if offset < paragraph.location {
                shifted[offset] = id
            } else if offset >= oldEnd, offset + delta > 0, offset + delta < storage.length, storage.mutableString.character(at: offset + delta - 1) == 10 {
                shifted[offset + delta] = id
            }
        }
        visibleLabels = shifted
        trackingEdits = true
        schedule()
    }

    func finishReplacement() {
        replacing = false
    }

    func resetForReplacement() {
        replacing = true
        visibleLabels.removeAll()
        trackingEdits = false
        pendingOpen.removeAll()
        didRestore = false
        endArrival()
        labels.removeAll()
        regions.removeAll()
        regionsRevision = nil
        view?.foldFilter?.install([])
        view?.foldFilter = nil
        schedule()
    }

    func detach() {
        onDetach?()
        endArrival()
        view?.foldFilter?.install([])
        view?.foldFilter = nil
        buttons.values.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        view = nil
        // Detach may run inside updateNSView. A replacement may mount
        // before the deferred publication, including for the same note.
        if state.mountedLive === self {
            state.mountedLive = nil
            DispatchQueue.main.async { [weak state] in
                guard let state, state.mountedLive == nil else { return }
                state.liveCount = nil
            }
        }
    }

    /// Marks a heading reached from a link or the outline. The caret is already there.
    func arrive(at offset: Int) {
        endArrival()
        guard active, let view, let text = view.textStorage?.mutableString, offset < text.length else { return }
        let label = text.paragraphRange(for: NSRange(location: offset, length: 0)).location
        let cue = SectionArrivalCue(in: view)
        cue.onDismiss = { [weak self] in self?.schedule() }
        arrival = (label, cue, false)
        schedule()
    }

    func endArrival() {
        guard let arrival else { return }
        self.arrival = nil
        arrival.cue.remove()
        // This can run while TextKit is processing an edit, which may also
        // replace the filter. Keep it until its heading is back to normal.
        guard let filter = view?.foldFilter, filter.reservedLabel != nil else { return }
        DispatchQueue.main.async { [weak self] in
            if self?.arrival == nil || self?.arrival?.label != filter.reservedLabel { filter.reserveSpace(at: nil) }
        }
    }

    private var current: Bool {
        state.documentID == documentID && state.isUsingEditor && view?.livePreview != nil
    }

    /// A finished parse is published before sync rebuilds the source ranges.
    /// Folding in between could hide the wrong lines.
    private var regionsAreCurrent: Bool {
        state.model != nil && regionsRevision == state.modelRevision
    }

    private func publishCount() {
        state.liveCount = regionsAreCurrent ? view?.foldFilter?.bodies.count ?? 0 : nil
    }

    private var active: Bool {
        current && view?.researchCovered == false
    }

    func resumeSync() {
        guard pendingSync else { return }
        DispatchQueue.main.async { [weak self] in
            if self?.pendingSync == true { self?.sync() }
        }
    }

    /// Called by EditorPane's task, outside SwiftUI view updates. Apply saved
    /// choices once. Subsequent parses can only retain exact shifted bodies.
    func sync() {
        guard active, let view, !view.hasMarkedText() else {
            pendingSync = true
            return
        }
        pendingSync = false
        defer { schedule() }
        guard let model = state.model, let text = view.textStorage?.mutableString else { return }
        state.mountedLive = self
        defer { publishCount() }
        labels.removeAll(keepingCapacity: true)
        regions.removeAll(keepingCapacity: true)
        trackingEdits = false
        for region in model.regions {
            var body = LiveFoldFilter.Body(region)
            guard body.range.lowerBound > 0, body.range.upperBound <= text.length else { continue }
            // A hidden dialect comment can leave a mapped boundary partway
            // through a source line. TextKit skips only whole paragraphs.
            if body.label > 0, text.character(at: body.label - 1) != 10 {
                body.label = text.paragraphRange(for: NSRange(location: body.label, length: 0)).location
            }
            if text.character(at: body.range.lowerBound - 1) != 10 ||
                (body.range.upperBound < text.length && text.character(at: body.range.upperBound - 1) != 10) {
                let paragraph = text.paragraphRange(for: NSRange(body.range))
                guard paragraph.location > body.label else { continue }
                body.range = paragraph.location..<NSMaxRange(paragraph)
            }
            regions.append(body)
            labels[body.label] = body
        }
        regionsRevision = state.modelRevision
        if didRestore {
            guard let filter = view.foldFilter else { return }
            // A list item and its first heading can share the same button.
            var byID: [MarkdownFoldID: LiveFoldFilter.Body] = [:]
            for region in regions {
                if let id = region.id, state.closed.contains(id) { byID[id] = region }
            }
            let remaining = filter.bodies.filter { body in
                guard let id = body.id, let region = byID[id] else { return false }
                return body.label == region.label && body.range == region.range
            }
            if remaining.count != filter.bodies.count { apply(remaining) }
            return
        }
        didRestore = true
        guard !state.closed.isEmpty else { return }
        let saved = regions.filter { $0.id.map(state.closed.contains) == true }
        guard LiveFoldFilter(view).fits(saved) else {
            message(Self.limitMessage)
            return
        }
        let selected = saved.filter { body in
            view.selectedRanges.contains { body.range.intersectsSelection($0.rangeValue, length: text.length) }
        }
        if !selected.isEmpty { state.open(Set(selected.compactMap(\.id))) }
        apply(saved.filter { body in body.id.map(state.closed.contains) == true })
    }

    private func apply(_ bodies: [LiveFoldFilter.Body]) {
        guard let view, !bodies.isEmpty || view.foldFilter != nil else { return }
        let filter = view.foldFilter ?? LiveFoldFilter(view)
        let position = MarkdownViewport.capture(in: view)
        filter.onOpen = { [weak self] ids in
            guard let self else { return }
            schedule()
            pendingOpen.formUnion(ids)
            // Navigation can originate in updateNSView. Defer publication
            // and check identity again before touching the shared state.
            DispatchQueue.main.async { [weak self] in
                self?.publishPendingOpen()
            }
        }
        view.foldFilter = bodies.isEmpty ? nil : filter
        filter.install(bodies)
        publishCount()
        if var position {
            if let span = filter.hidden.first(where: { $0.contains(position.offset) }) {
                position.offset = max(0, span.lowerBound - 1)
            }
            position.restore(in: view)
        }
        schedule()
    }

    private func publishPendingOpen() {
        guard current, let view, !pendingOpen.isEmpty else { return }
        let ids = pendingOpen
        pendingOpen.removeAll()
        state.open(ids)
        publishCount()
        if view.foldFilter?.hidden.isEmpty == true { view.foldFilter = nil }
    }

    private func section(at offset: Int) -> MarkdownFoldID? {
        regions.last(where: {
            $0.label <= offset && (offset < $0.range.upperBound || offset == $0.range.upperBound && offset == view?.textStorage?.length)
        })?.id
    }

    func canToggle(at offset: Int) -> Bool {
        section(at: offset) != nil
    }

    func performFold(_ action: SelectableReaderView.Coordinator.FoldAction) {
        guard active, let view, !view.hasMarkedText() else { return }
        publishPendingOpen()
        switch action {
        case .none:
            state.open(Set(view.foldFilter?.bodies.compactMap(\.id) ?? []))
            apply([])
        case .all:
            if regionsAreCurrent { close(regions) }
        case .current:
            let offset = view.selectedRange().location
            // Match the first closed body shown by the gutter, even during a reparse.
            if let id = view.foldFilter?.bodies.first(where: { $0.label <= offset && offset < $0.range.lowerBound })?.id {
                toggle(id)
            } else if regionsAreCurrent, let id = section(at: offset) {
                toggle(id)
            }
        }
    }

    func toggle(_ id: MarkdownFoldID) {
        guard active, let view, !view.hasMarkedText() else { return }
        publishPendingOpen()
        let current = view.foldFilter?.bodies ?? []
        if current.contains(where: { $0.id == id }) {
            state.open([id])
            apply(current.filter { $0.id != id })
        } else if regionsAreCurrent {
            var ids = Set(current.compactMap(\.id))
            ids.insert(id)
            close(regions.filter { $0.id.map(ids.contains) == true })
        }
    }

    private func close(_ bodies: [LiveFoldFilter.Body]) {
        guard let view, let length = view.textStorage?.length else { return }
        guard LiveFoldFilter(view).fits(bodies) else {
            message(Self.declinedMessage(hasFolds: view.foldFilter?.hidden.isEmpty == false))
            return
        }
        for body in bodies where view.selectedRanges.contains(where: { body.range.intersectsSelection($0.rangeValue, length: length) }) {
            view.setSelectedRange(NSRange(location: max(0, body.range.lowerBound - 1), length: 0))
            break
        }
        state.close(Set(bodies.compactMap(\.id)))
        apply(bodies)
    }

    func schedule() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.scheduled = false
            self?.updateButtons()
        }
    }

    func updateButtons() {
        guard let view, let layout = view.textLayoutManager, let storage = view.textContentStorage, let text = view.textStorage?.mutableString else { return }
        let origin = view.textContainerOrigin
        let visible = view.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let first = layout.textLayoutFragment(for: NSPoint(x: 0, y: max(0, visible.minY)))?.rangeInElement.location
        var displayed: [Int: MarkdownFoldID] = [:]
        var previous = buttons
        var arrived = false
        buttons.removeAll(keepingCapacity: true)
        if !visible.isEmpty, !labels.isEmpty || view.foldFilter?.hidden.isEmpty == false || arrival != nil {
            layout.enumerateTextLayoutFragments(from: first, options: []) { fragment in
                let frame = fragment.layoutFragmentFrame
                guard frame.minY < visible.maxY else { return false }
                guard frame.maxY > visible.minY else { return true }
                let offset = storage.offset(from: storage.documentRange.location, to: fragment.rangeInElement.location)
                let anchor = view.foldFilter?.bodies.first { $0.label == offset }
                if offset == arrival?.label {
                    arrived = true
                    showArrival(fragment, body: anchor, text: text)
                }
                guard let id = anchor?.id ?? (trackingEdits ? visibleLabels[offset] : labels[offset]?.id), offset < text.length else { return true }
                displayed[offset] = id
                let collapsed = anchor != nil
                let button = previous.removeValue(forKey: id) ?? FoldButton()
                button.onPress = { [weak self] in self?.toggle(id) }
                let length = min(80, text.paragraphRange(for: NSRange(location: offset, length: 0)).length)
                let title = UTF16TextUtilities.safeSubstring(in: text, range: NSRange(location: offset, length: length)).trimmingCharacters(in: .whitespacesAndNewlines)
                let line = fragment.textLineFragments.first
                let y = frame.minY + (line.map(Self.center(of:)) ?? frame.height / 2)
                // The symbol stays centered in a larger target that ends just before the text.
                let height = min(32, max(20, line?.typographicBounds.height ?? 20))
                // A leading number can itself run left-to-right within an RTL line.
                var x = max(0, origin.x - 27)
                let rtl = layout.baseWritingDirection(at: fragment.rangeInElement.location) == .rightToLeft
                button.configure(title: title, collapsed: collapsed, rtl: rtl, colors: view.foldColors)
                if rtl, let line {
                    x = origin.x + frame.minX + line.typographicBounds.maxX + 1
                }
                let buttonFrame = NSRect(x: x, y: round(origin.y + y - height / 2), width: 26, height: height)
                if button.frame != buttonFrame { button.frame = buttonFrame }
                if button.superview == nil { view.addSubview(button) }
                buttons[id] = button
                return true
            }
        }
        if !trackingEdits { visibleLabels = displayed }
        previous.values.forEach { $0.removeFromSuperview() }
        if arrival?.seen == true, !arrived { endArrival() }
    }

    /// Extra line spacing sits above the letters. Center on the capitals
    /// instead of the full line, which is most noticeable in a large heading.
    private static func center(of line: NSTextLineFragment) -> CGFloat {
        guard let font = font(of: line) else { return line.typographicBounds.midY }
        return line.typographicBounds.minY + line.glyphOrigin.y - font.capHeight / 2
    }

    private static func font(of line: NSTextLineFragment) -> NSFont? {
        let text = line.attributedString.string as NSString
        let range = NSIntersectionRange(line.characterRange, NSRange(location: 0, length: text.length))
        let skipped = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{2060}"))
        let first = text.rangeOfCharacter(from: skipped.inverted, options: [], range: range).location
        return first == NSNotFound ? nil : line.attributedString.attribute(.font, at: first, effectiveRange: nil) as? NSFont
    }

    private func showArrival(_ fragment: NSTextLayoutFragment, body: LiveFoldFilter.Body?, text: NSMutableString) {
        guard let view, let arrival, let layout = view.textLayoutManager else { return }
        self.arrival?.seen = true
        let origin = view.textContainerOrigin
        let frame = fragment.layoutFragmentFrame
        let lines = fragment.textLineFragments.filter { $0.characterRange.length > 0 }.map { line in
            let bounds = line.typographicBounds.offsetBy(dx: origin.x + frame.minX, dy: origin.y + frame.minY)
            guard let font = Self.font(of: line) else { return bounds }
            return SectionArrivalCue.box(baseline: bounds.minY + line.glyphOrigin.y, font: font, x: bounds.minX...bounds.maxX)
        }
        let source = UTF16TextUtilities.safeSubstring(in: text, range: text.paragraphRange(for: NSRange(location: arrival.label, length: 0)))
        let heading = SectionArrivalCue.Heading(
            lines: lines, column: origin.x...(origin.x + max(0, view.textContainer?.size.width ?? 0)),
            rtl: layout.baseWritingDirection(at: fragment.rangeInElement.location) == .rightToLeft, title: FoldButton.label(for: source)
        )
        let needsSpace = body != nil && arrival.cue.offersSection && SectionArrivalCue.needsReservedSpace(for: heading)
        let reserved = needsSpace ? arrival.label : nil
        if let filter = view.foldFilter, filter.reservedLabel != reserved {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.arrival?.label == arrival.label, self.view?.foldFilter === filter else { return }
                filter.reserveSpace(at: reserved)
                schedule()
            }
        }
        let offered = arrivalButton != nil
        arrival.cue.update(heading, isFolded: body != nil, colors: view.foldColors) { [weak self] in
            guard let id = body?.id else { return }
            self?.toggle(id)
        }
        if !offered { arrival.cue.offerNextStep() }
    }
}

private extension Range<Int> {
    func intersectsSelection(_ range: NSRange, length: Int) -> Bool {
        if range.length > 0 { return overlaps(range.location..<NSMaxRange(range)) }
        return contains(range.location) || (range.location == length && upperBound == length)
    }
}

final class FoldButton: NSButton {
    var onPress: (() -> Void)?
    private var previousTitle: String?
    private var previousSymbol: String?

    static func symbol(collapsed: Bool, rtl: Bool) -> String {
        collapsed ? (rtl ? "chevron.left.circle.fill" : "chevron.right.circle.fill") : "chevron.down"
    }

    static func label(for source: String) -> String {
        let label = source.replacingOccurrences(of: #"^(?:>\s*)*(?:#{1,6}(?:\s+|$)|(?:[-+*]|\d+[.)])\s+(?:\[[ xX]\]\s*)?)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? "section" : label
    }

    func configure(title: String, collapsed: Bool, rtl: Bool, colors: ThemePaletteColors?) {
        let symbol = Self.symbol(collapsed: collapsed, rtl: rtl)
        let tint = collapsed ? colors?.accent.nsColor : colors?.mutedText.nsColor
        if contentTintColor != tint { contentTintColor = tint }
        guard previousTitle != title || previousSymbol != symbol else { return }
        previousTitle = title
        previousSymbol = symbol
        let action = collapsed ? "Unfold" : "Fold"
        toolTip = "\(action) \(Self.label(for: title))"
        setAccessibilityLabel(toolTip)
        setAccessibilityValue(collapsed ? "Collapsed" : "Expanded")
        setAccessibilityExpanded(!collapsed)
        isBordered = false
        imagePosition = .imageOnly
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: action)
        target = self
        self.action = #selector(activate)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, let onPress else { return false }
        onPress()
        return true
    }

    @objc private func activate() { onPress?() }
}
