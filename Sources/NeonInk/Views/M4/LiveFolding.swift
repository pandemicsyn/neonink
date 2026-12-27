import AppKit
import NeonInkCore
import NeonInkRendering

@MainActor
final class LiveFolding {
    private weak var view: MarkdownSourceTextView?
    let state: MarkdownFoldState
    let documentID: DocumentID
    private let message: (String) -> Void
    private(set) var buttons: [MarkdownFoldID: FoldButton] = [:]
    private var labels: [Int: LiveFoldFilter.Body] = [:]
    private var regions: [LiveFoldFilter.Body] = []
    private var scheduled = false
    private var pendingOpen = Set<MarkdownFoldID>()
    private var pendingSync = false
    private var didRestore = false
    private var scrollObserver: NSObjectProtocol?

    init(view: MarkdownSourceTextView, state: MarkdownFoldState, documentID: DocumentID, message: @escaping (String) -> Void) {
        self.view = view
        self.state = state
        self.documentID = documentID
        self.message = message
        if let clip = view.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule() }
            }
        }
    }

    isolated deinit {
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
    }

    func resetForReplacement() {
        pendingOpen.removeAll()
        didRestore = false
        labels.removeAll()
        regions.removeAll()
        view?.foldFilter?.install([])
        view?.foldFilter = nil
        schedule()
    }

    func detach() {
        view?.foldFilter?.install([])
        view?.foldFilter = nil
        buttons.values.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        view = nil
    }

    private var active: Bool {
        state.documentID == documentID && state.isUsingEditor && view?.livePreview != nil && view?.researchCovered == false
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
        labels.removeAll(keepingCapacity: true)
        regions.removeAll(keepingCapacity: true)
        guard let model = state.model, let text = view.textStorage?.mutableString else { return }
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
        if didRestore {
            guard let filter = view.foldFilter else { return }
            let remaining = filter.bodies.filter { body in
                guard let id = body.id, let region = labels[body.label] else { return false }
                return id == region.id && body.range == region.range && state.closed.contains(id)
            }
            if remaining.count != filter.bodies.count { apply(remaining) }
            return
        }
        didRestore = true
        guard !state.closed.isEmpty else { return }
        let saved = regions.filter { $0.id.map(state.closed.contains) == true }
        guard LiveFoldFilter(view).fits(saved) else {
            message("Some sections are too long to fold in Live. Switch to Read to see your saved folds.")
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
        if var position {
            if let span = filter.hidden.first(where: { $0.contains(position.offset) }) {
                position.offset = max(0, span.lowerBound - 1)
            }
            position.restore(in: view)
        }
        schedule()
    }

    private func publishPendingOpen() {
        guard active, let view, !pendingOpen.isEmpty else { return }
        let ids = pendingOpen
        pendingOpen.removeAll()
        state.open(ids)
        if view.foldFilter?.hidden.isEmpty == true { view.foldFilter = nil }
    }

    func performFold(_ action: SelectableReaderView.Coordinator.FoldAction) {
        guard active, let view, !view.hasMarkedText() else { return }
        publishPendingOpen()
        switch action {
        case .none:
            state.open(Set(view.foldFilter?.bodies.compactMap(\.id) ?? []))
            apply([])
        case .all:
            if state.model != nil { close(regions) }
        case .current:
            let offset = view.selectedRange().location
            if state.model != nil, let id = regions.last(where: {
                $0.label <= offset && (offset < $0.range.upperBound || offset == $0.range.upperBound && offset == view.textStorage?.length)
            })?.id {
                toggle(id)
            } else if let body = view.foldFilter?.bodies.last(where: { $0.label <= offset && offset < $0.range.lowerBound }), let id = body.id {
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
        } else if state.model != nil {
            var ids = Set(current.compactMap(\.id))
            ids.insert(id)
            close(regions.filter { $0.id.map(ids.contains) == true })
        }
    }

    private func close(_ bodies: [LiveFoldFilter.Body]) {
        guard let view, let length = view.textStorage?.length else { return }
        guard LiveFoldFilter(view).fits(bodies) else {
            message("Live can hide up to 3,000 lines at once. Switch to Read to fold more.")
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
        var previous = buttons
        buttons.removeAll(keepingCapacity: true)
        if !visible.isEmpty, !labels.isEmpty || view.foldFilter?.hidden.isEmpty == false {
            layout.enumerateTextLayoutFragments(from: first, options: []) { fragment in
                let frame = fragment.layoutFragmentFrame
                guard frame.minY < visible.maxY else { return false }
                guard frame.maxY > visible.minY else { return true }
                let offset = storage.offset(from: storage.documentRange.location, to: fragment.rangeInElement.location)
                let anchor = view.foldFilter?.bodies.first { $0.label == offset }
                guard let id = anchor?.id ?? labels[offset]?.id, offset < text.length else { return true }
                let collapsed = anchor != nil
                let button = previous.removeValue(forKey: id) ?? FoldButton()
                button.onPress = { [weak self] in self?.toggle(id) }
                let length = min(80, text.paragraphRange(for: NSRange(location: offset, length: 0)).length)
                let title = UTF16TextUtilities.safeSubstring(in: text, range: NSRange(location: offset, length: length)).trimmingCharacters(in: .whitespacesAndNewlines)
                button.configure(title: title, collapsed: collapsed)
                let line = fragment.textLineFragments.first
                let y = frame.minY + (line?.typographicBounds.midY ?? frame.height / 2)
                // TextKit 2 measures the upstream edge from the line origin.
                // For RTL the first logical character starts on the right.
                var x = max(0, origin.x - 24)
                if let line, line.characterRange.length > 0,
                   line.locationForCharacter(at: 0).x > line.typographicBounds.width / 2 {
                    x = origin.x + frame.minX + line.typographicBounds.maxX + 4
                }
                let buttonFrame = NSRect(x: x, y: round(origin.y + y - 10), width: 20, height: 20)
                if button.frame != buttonFrame { button.frame = buttonFrame }
                if button.superview == nil { view.addSubview(button) }
                buttons[id] = button
                return true
            }
        }
        previous.values.forEach { $0.removeFromSuperview() }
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
    func configure(title: String, collapsed: Bool) {
        let action = collapsed ? "Unfold" : "Fold"
        guard toolTip != "\(action) \(title)" else { return }
        toolTip = "\(action) \(title)"
        setAccessibilityLabel(toolTip)
        setAccessibilityValue(collapsed ? "Collapsed" : "Expanded")
        setAccessibilityExpanded(!collapsed)
        isBordered = false
        imagePosition = .imageOnly
        image = NSImage(systemSymbolName: collapsed ? "chevron.right.circle.fill" : "chevron.down", accessibilityDescription: action)
        contentTintColor = collapsed ? .controlAccentColor : .secondaryLabelColor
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
