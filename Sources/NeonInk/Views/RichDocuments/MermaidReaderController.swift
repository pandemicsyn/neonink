import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

enum MermaidDiagramRenderState {
    case pending
    case loading
    case rendered(NSImage)
    case failed(MermaidFailureReason)

    var renderedImage: NSImage? { if case .rendered(let image) = self { image } else { nil } }
    var failureReason: MermaidFailureReason? { if case .failed(let reason) = self { reason } else { nil } }
    var isFailed: Bool { failureReason != nil }
}

// MARK: - Reader Controller

@MainActor
final class MermaidReaderController {
    static let maxConcurrentRenders = 2
    static let maxNearbyPrefetchSlots = 2
    static let maxMountedOverlays = 12
    private static let widthChangeThreshold = 8
    static let minRequestWidth: CGFloat = 120
    static let maxRequestWidth: CGFloat = 4_096
    static let minRequestScale: CGFloat = 1.0
    static let maxRequestScale: CGFloat = 3.0
    static let headerBarHeight: CGFloat = 32
    static let sourceHeaderOverlayHeight: CGFloat = 28

    /// Only open readers retain the renderer and decoded images. A separate state
    /// directory (e.g. a demo launch) must also have its own disk and memory cache.
    private static let services = NSMapTable<NSURL, MermaidSnapshotService>.strongToWeakObjects()

    static func defaultService(for stateURL: URL = PersistenceStore().fileURL) -> MermaidSnapshotService {
        let cache = stateURL.deletingLastPathComponent().appendingPathComponent("Caches/Mermaid", isDirectory: true)
        if let service = services.object(forKey: cache as NSURL) { return service }
        let service = MermaidSnapshotService(cacheDirectoryURL: cache)
        services.setObject(service, forKey: cache as NSURL)
        return service
    }

    struct Slot {
        var descriptor: RenderedMermaidDiagram
        var overlayView: NSHostingView<MermaidDiagramCardView>?
        var state: MermaidDiagramRenderState = .pending
        var showsSourceOverride = false
        var lastRenderedSize: CGSize?
        var needsLayoutSync = false
        var isShowingDiagram: Bool { state.renderedImage != nil && !showsSourceOverride }
    }

    private struct ActiveRenderTask {
        let token: UUID
        let cacheKey: MermaidCacheKey
        var priority: MermaidRenderPriority
        let task: Task<Void, Never>
    }

    private struct SyncKey: Equatable {
        let docID: DocumentID?
        let docURL: URL?
        let revision: String?
        let renderedIdentity: ObjectIdentifier
        let serviceID: ObjectIdentifier
        var requestWidth: Int
        var scalePercent: Int
        let theme: ResolvedThemeSnapshot
        var themeStyle: MermaidThemeStyle { MermaidThemeStyle(snapshot: theme) }
    }

    enum OverlayAccessibilityActionKind {
        case showSource
        case showDiagram
        case zoom
        case retry
        case copySource
    }

    /// Transparent, accessibility-ignored cell for Mermaid height-reservation attachments so
    /// VoiceOver sees the hosted Mermaid overlay group instead of an unlabeled `AXUnknown` spacer.
    @MainActor
    private final class IgnoredMermaidPlaceholderCell: NSTextAttachmentCell {
        override func isAccessibilityElement() -> Bool { false }
        override func cellSize() -> NSSize { .zero }
        override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {}
    }

    static func makeIgnoredPlaceholderAttachment(reservedSize: CGSize) -> MermaidPlaceholderAttachment {
        let attachment = MermaidPlaceholderAttachment(reservedSize: reservedSize)
        let cell = IgnoredMermaidPlaceholderCell()
        cell.attachment = attachment
        attachment.attachmentCell = cell
        return attachment
    }

    static func installIgnoredPlaceholderAttachments(
        for diagrams: [RenderedMermaidDiagram],
        in storage: NSTextStorage
    ) {
        for descriptor in diagrams where NSMaxRange(descriptor.attachmentRange) <= storage.length {
            guard let original = storage.attribute(
                .attachment,
                at: descriptor.attachmentRange.location,
                effectiveRange: nil
            ) as? MermaidPlaceholderAttachment else { continue }
            storage.addAttribute(
                .attachment,
                value: makeIgnoredPlaceholderAttachment(reservedSize: original.bounds.size),
                range: descriptor.attachmentRange
            )
        }
    }

    private weak var scrollView: NSScrollView?
    private weak var textView: NeonInkTextView?
    private weak var layoutManager: NeonInkLayoutManager?
    private var onLayoutMutation: ((() -> Void) -> Void)?
    private var snapshotService: MermaidSnapshotService?
    private let scopeID = UUID()
    private var syncKey: SyncKey?
    private var isAdjustingLayout = false
    private var activeTasks: [String: ActiveRenderTask] = [:]
    private var scheduleTask: Task<Void, Never>?

    private(set) var generation: UInt64 = 0
    private(set) var slots: [Slot] = []
    var onHeightChange: (() -> Void)?
    var diagramViewer: ((DiagramWindowOrigin) -> MermaidDiagramZoomWindowController)?
    private var headings: [RenderedHeading] = []
    private(set) var zoomWindowController: MermaidDiagramZoomWindowController?

    init(
        scrollView: NSScrollView,
        textView: NeonInkTextView,
        layoutManager: NeonInkLayoutManager,
        onLayoutMutation: @escaping (() -> Void) -> Void
    ) {
        (self.scrollView, self.textView, self.layoutManager, self.onLayoutMutation) = (scrollView, textView, layoutManager, onLayoutMutation)
    }

    isolated deinit { detach() }

    func slot(for id: String) -> Slot? { slots.first { $0.descriptor.id == id } }

    func sync(
        documentID: DocumentID?,
        documentURL: URL?,
        sourceRevision: String?,
        renderedDocument: RenderedMarkdownDocument?,
        themeSnapshot: ResolvedThemeSnapshot,
        contentWidth: CGFloat,
        snapshotService: MermaidSnapshotService?
    ) {
        guard let renderedDocument, !renderedDocument.mermaidDiagrams.isEmpty else {
            clear()
            return
        }

        let resolvedService = snapshotService ?? Self.defaultService()
        if let previousService = self.snapshotService, previousService !== resolvedService {
            previousService.endScope(scopeID)
        }
        self.snapshotService = resolvedService

        let (requestWidth, scalePercent) = viewportMetrics(fallbackWidth: contentWidth)
        var newKey = SyncKey(
            docID: documentID,
            docURL: documentURL?.standardizedFileURL,
            revision: sourceRevision,
            renderedIdentity: ObjectIdentifier(renderedDocument.attributedString),
            serviceID: ObjectIdentifier(resolvedService),
            requestWidth: requestWidth,
            scalePercent: scalePercent,
            theme: themeSnapshot
        )
        if let previous = syncKey, previous.docID == newKey.docID, previous.docURL == newKey.docURL,
           previous.scalePercent == scalePercent, abs(requestWidth - previous.requestWidth) < Self.widthChangeThreshold {
            newKey.requestWidth = previous.requestWidth
        }
        if syncKey == newKey {
            syncOverlayFrames()
            return
        }

        let diagrams = renderedDocument.mermaidDiagrams
        let isReflow = syncKey.map {
            $0.docID == newKey.docID
                && $0.docURL == newKey.docURL
                && $0.revision == newKey.revision
                && $0.serviceID == newKey.serviceID
        } == true
            && slots.count == diagrams.count
            && zip(slots, diagrams).allSatisfy { $0.descriptor.id == $1.id && $0.descriptor.source == $1.source }

        if isReflow {
            let previousKey = syncKey
            syncKey = newKey
            headings = renderedDocument.headings
            for i in diagrams.indices {
                slots[i].descriptor = diagrams[i]
                if previousKey?.renderedIdentity != newKey.renderedIdentity {
                    slots[i].needsLayoutSync = true
                }
            }
            if zoomWindowController?.window?.isVisible == true {
                zoomWindowController?.applyTheme(themeSnapshot)
            }
            let renderInputsChanged = previousKey?.themeStyle != newKey.themeStyle
                || previousKey?.requestWidth != newKey.requestWidth
                || previousKey?.scalePercent != newKey.scalePercent
            if renderInputsChanged {
                resetSlotsForRerender()
            } else {
                for i in slots.indices where slots[i].overlayView != nil {
                    refreshCard(at: i)
                }
                syncOverlayFrames()
                scheduleVisibleAndNearbyWork()
            }
            return
        }

        clear()
        self.snapshotService = resolvedService
        syncKey = newKey
        headings = renderedDocument.headings
        slots = diagrams.map { Slot(descriptor: $0) }
        syncOverlayFrames()
        enqueueSchedule()
    }

    func handleViewportChanged() {
        guard !isAdjustingLayout, !slots.isEmpty else { return }
        if var key = syncKey {
            let (requestWidth, scalePercent) = viewportMetrics(fallbackWidth: CGFloat(key.requestWidth) + 28)
            if abs(requestWidth - key.requestWidth) >= Self.widthChangeThreshold || scalePercent != key.scalePercent {
                (key.requestWidth, key.scalePercent) = (requestWidth, scalePercent)
                syncKey = key
                resetSlotsForRerender()
                return
            }
        }
        syncOverlayFrames()
        scheduleVisibleAndNearbyWork()
    }

    func clear() {
        guard syncKey != nil || !slots.isEmpty || !activeTasks.isEmpty else { return }
        invalidateWork()
        if zoomWindowController?.showInDocument != nil {
            zoomWindowController = nil
        } else { closeZoomWindow() }
        headings.removeAll()
        let hadOverlays = textView?.accessibleOverlayViews.isEmpty == false
        for i in slots.indices {
            slots[i].overlayView?.removeFromSuperview()
            slots[i].overlayView = nil
        }
        slots.removeAll()
        syncKey = nil
        textView?.accessibleOverlayViews = []
        textView?.accessibleOverlayActions = nil
        if hadOverlays, let textView {
            NSAccessibility.post(element: textView, notification: .layoutChanged)
        }
    }

    func detach() {
        clear()
        snapshotService?.endScope(scopeID)
        snapshotService = nil
        (scrollView, textView, layoutManager, onLayoutMutation) = (nil, nil, nil, nil)
    }

    // MARK: - User Actions

    func toggleSourceVisibility(for diagramID: String) {
        guard let i = slots.firstIndex(where: { $0.descriptor.id == diagramID }) else { return }
        slots[i].showsSourceOverride.toggle()
        refreshCard(at: i)
        applySlotLayout(at: i)
    }

    func retryDiagram(for diagramID: String) {
        guard let i = slots.firstIndex(where: { $0.descriptor.id == diagramID }) else { return }
        guard !slots[i].descriptor.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        activeTasks.removeValue(forKey: diagramID)?.task.cancel()
        slots[i].state = .pending
        slots[i].showsSourceOverride = false
        refreshCard(at: i)
        applySlotLayout(at: i)
        scheduleVisibleAndNearbyWork()
    }

    func copySource(for diagramID: String) {
        guard let slot = slot(for: diagramID) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(slot.descriptor.source, forType: .string)
    }

    func openZoomViewer(for diagramID: String) {
        guard let slot = slot(for: diagramID) else { return }
        let origin = syncKey?.docID.map { id in
            DiagramWindowOrigin(document: id, revision: syncKey?.revision, diagramID: diagramID,
                                ordinal: slot.descriptor.index + 1, source: slot.descriptor.source,
                                section: headings.last(where: { $0.range.location < slot.descriptor.range.location })?.outline.title)
        }
        let zoom = origin.flatMap { diagramViewer?($0) } ?? zoomWindowController ?? MermaidDiagramZoomWindowController()
        zoomWindowController = zoom
        configureZoom(zoom, for: slot, origin: origin)
        zoom.present(relativeTo: textView?.window)
    }

    func closeZoomWindow() {
        zoomWindowController?.close()
        zoomWindowController = nil
    }

    // MARK: - Deferred Visible-First Scheduling

    private func invalidateWork() {
        if let snapshotService {
            generation = max(generation &+ 1, snapshotService.advanceGeneration(for: scopeID))
        } else {
            generation &+= 1
        }
        scheduleTask?.cancel()
        scheduleTask = nil
        activeTasks.values.forEach { $0.task.cancel() }
        activeTasks.removeAll()
    }

    private func resetSlotsForRerender() {
        invalidateWork()
        for i in slots.indices {
            slots[i].state = .pending
            slots[i].needsLayoutSync = true
            refreshCard(at: i)
        }
        syncOverlayFrames()
        enqueueSchedule()
    }

    private func enqueueSchedule() {
        scheduleTask?.cancel()
        let gen = generation
        scheduleTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.generation == gen else { return }
            self.scheduleTask = nil
            self.scheduleVisibleAndNearbyWork()
        }
    }

    func scheduleVisibleAndNearbyWork() {
        guard !slots.isEmpty, let key = syncKey, let service = snapshotService,
              let visibleRect = currentVisibleRect(),
              let textView, let layoutManager, let storage = textView.textStorage else { return }

        let nearbyRect = visibleRect.insetBy(dx: 0, dy: -max(360, visibleRect.height * 0.75))
        let charWindow = candidateCharacterWindow(for: nearbyRect)

        var visible: [(Int, CGFloat)] = []
        var nearby: [(Int, CGFloat)] = []
        for i in slots.indices {
            let descriptor = slots[i].descriptor
            guard NSMaxRange(descriptor.range) <= storage.length else { continue }
            if let charWindow, !charWindow.overlaps(descriptor.range.location..<NSMaxRange(descriptor.range)) {
                continue
            }
            let rect = blockRect(for: descriptor, allowLayout: !layoutManager.allowsNonContiguousLayout)
            guard rect.height > 0 else { continue }
            if rect.intersects(visibleRect) {
                visible.append((i, abs(rect.midY - visibleRect.midY)))
            } else if rect.intersects(nearbyRect) {
                nearby.append((i, abs(rect.midY - visibleRect.midY)))
            }
        }

        let desired = visible.sorted { $0.1 < $1.1 }.map { ($0.0, MermaidRenderPriority.visible) }
            + nearby.sorted { $0.1 < $1.1 }.prefix(Self.maxNearbyPrefetchSlots).map { ($0.0, MermaidRenderPriority.prefetch) }
        let eligible = Set(desired.map { slots[$0.0].descriptor.id })

        // The service owns the bounded image cache. Keep only the layout size
        // of distant diagrams so scrolling back never needs to guess their height.
        for i in slots.indices where slots[i].state.renderedImage != nil && !eligible.contains(slots[i].descriptor.id) {
            slots[i].state = .pending
            refreshCard(at: i)
        }

        for (id, active) in activeTasks where !eligible.contains(id) {
            active.task.cancel()
            activeTasks.removeValue(forKey: id)
            if let i = slots.firstIndex(where: { $0.descriptor.id == id }), case .loading = slots[i].state {
                slots[i].state = .pending
                refreshCard(at: i)
            }
        }

        for (idx, priority) in desired {
            let id = slots[idx].descriptor.id
            if priority == .visible, var active = activeTasks[id], active.priority < .visible {
                active.priority = .visible
                activeTasks[id] = active
                service.updatePriority(.visible, for: active.cacheKey)
                continue
            }
            guard case .pending = slots[idx].state, activeTasks[id] == nil else { continue }

            let descriptor = slots[idx].descriptor
            let request = makeRequest(for: descriptor, key: key, priority: priority)
            if let cached = service.cachedSnapshot(for: request) {
                applyRenderedSnapshot(cached, at: idx)
                continue
            }

            // One serial WebKit renderer serves all slots. Start prefetch only
            // when idle, leaving room to prioritize a newly visible diagram.
            guard activeTasks.count < Self.maxConcurrentRenders,
                  priority == .visible || activeTasks.isEmpty else { continue }
            startRenderTask(at: idx, request: request, service: service)
        }
    }

    private func startRenderTask(at index: Int, request: MermaidSnapshotRequest, service: MermaidSnapshotService) {
        let descriptor = slots[index].descriptor
        slots[index].state = .loading
        refreshCard(at: index)

        let token = UUID()
        let cacheKey = service.cacheKey(for: request)
        let expectedGen = generation
        let task = Task { @MainActor [weak self] in
            let outcome = await service.snapshot(for: request)
            guard let self, !Task.isCancelled else { return }
            guard self.activeTasks[descriptor.id]?.token == token else { return }
            self.activeTasks.removeValue(forKey: descriptor.id)
            guard expectedGen == self.generation,
                  let i = self.slots.firstIndex(where: { $0.descriptor.id == descriptor.id }) else { return }

            switch outcome {
            case .snapshot(let snapshot, _):
                self.applyRenderedSnapshot(snapshot, at: i)
            case .fallbackToSource(_, let reason):
                self.applyFailure(reason, at: i)
            case .cancelled, .stale:
                if case .loading = self.slots[i].state {
                    self.slots[i].state = .pending
                    self.refreshCard(at: i)
                }
                return
            }
            self.scheduleVisibleAndNearbyWork()
        }
        activeTasks[descriptor.id] = ActiveRenderTask(token: token, cacheKey: cacheKey, priority: request.priority, task: task)
    }

    private func applyRenderedSnapshot(_ snapshot: MermaidSnapshot, at index: Int) {
        slots[index].state = .rendered(snapshot.makeNSImage())
        slots[index].lastRenderedSize = snapshot.intrinsicSize
        refreshCard(at: index)
        applySlotLayout(at: index)
        updateZoomWindowIfActive(for: slots[index])
    }

    private func applyFailure(_ reason: MermaidFailureReason, at index: Int) {
        slots[index].state = .failed(reason)
        slots[index].lastRenderedSize = nil
        refreshCard(at: index)
        applySlotLayout(at: index)
        updateZoomWindowIfActive(for: slots[index])
    }

    // MARK: - Adaptive Height & Scroll-Jump Compensation

    private func applySlotLayout(at index: Int, refreshFrames: Bool = true) {
        guard !isAdjustingLayout, slots.indices.contains(index),
              let scrollView, let textView, let layoutManager,
              let container = textView.textContainer, let storage = textView.textStorage else { return }
        let slot = slots[index]
        let descriptor = slot.descriptor
        guard NSMaxRange(descriptor.range) <= storage.length else { return }

        slots[index].needsLayoutSync = false
        isAdjustingLayout = true
        defer {
            isAdjustingLayout = false
            if refreshFrames { syncOverlayFrames() }
        }

        let oldRect = blockRect(for: descriptor, allowLayout: true)
        let oldScrollY = scrollView.contentView.bounds.minY
        let containerW = max(Self.minRequestWidth, container.size.width - container.lineFragmentPadding * 2)
        let attachment = storage.attribute(.attachment, at: descriptor.attachmentRange.location, effectiveRange: nil) as? MermaidPlaceholderAttachment
        let mutate: (() -> Void) -> Void = { work in if let onLayoutMutation = self.onLayoutMutation { onLayoutMutation(work) } else { work() } }

        var targetInner: CGFloat?
        if let image = slot.state.renderedImage, !slot.showsSourceOverride {
            targetInner = max(Self.headerBarHeight + 24, Self.targetCardHeight(for: image.size, contentWidth: containerW) - 12)
        } else if !slot.showsSourceOverride && !slot.state.isFailed {
            if let priorSize = slot.lastRenderedSize {
                targetInner = max(Self.headerBarHeight + 24, Self.targetCardHeight(for: priorSize, contentWidth: containerW) - 12)
            } else if descriptor.estimatedHeight > 0 {
                targetInner = descriptor.estimatedHeight
            }
        }
        let sourceHeight = measureRect(descriptor.sourceRange, allowLayout: true).height
        let spacerH: CGFloat = targetInner.map { max(0, ceil($0 - sourceHeight)) } ?? 0
        let newBounds = spacerH > 0 ? CGRect(x: 0, y: 0, width: containerW, height: spacerH) : .zero

        let style = storage.attribute(.paragraphStyle, at: descriptor.attachmentRange.location, effectiveRange: nil) as? NSParagraphStyle
        if attachment?.bounds != newBounds || style?.minimumLineHeight != spacerH {
            mutate {
                // NSTextStorage shares attributes with the immutable rendered
                // document. Only replace attributes in this reader's storage.
                let updated = style?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                updated.minimumLineHeight = spacerH
                storage.addAttributes([
                    .attachment: Self.makeIgnoredPlaceholderAttachment(reservedSize: newBounds.size),
                    .paragraphStyle: updated
                ], range: descriptor.attachmentRange)
                layoutManager.invalidateLayout(forCharacterRange: descriptor.range, actualCharacterRange: nil)
                layoutManager.invalidateDisplay(forCharacterRange: descriptor.range)
                layoutManager.ensureLayout(forCharacterRange: descriptor.range)
                textView.needsDisplay = true
            }
        }

        let deltaY = blockRect(for: descriptor, allowLayout: true).height - oldRect.height
        if oldRect.height > 0 && oldRect.minY < oldScrollY && abs(deltaY) > 0.5 {
            mutate {
                scrollView.contentView.scroll(to: NSPoint(x: scrollView.contentView.bounds.minX, y: max(0, oldScrollY + deltaY)))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
        if abs(deltaY) > 0.5 { onHeightChange?() }
    }

    func syncOverlayFrames() {
        guard let textView, let layoutManager, let storage = textView.textStorage,
              let theme = syncKey?.theme, let visibleRect = currentVisibleRect() else { return }

        let mountRect = visibleRect.insetBy(dx: 0, dy: -max(600, visibleRect.height * 1.5))
        let charWindow = candidateCharacterWindow(for: mountRect)

        var candidates: [(index: Int, rect: NSRect, distance: CGFloat)] = []
        for i in slots.indices {
            let descriptor = slots[i].descriptor
            guard NSMaxRange(descriptor.range) <= storage.length else { continue }
            if let charWindow, !charWindow.overlaps(descriptor.range.location..<NSMaxRange(descriptor.range)) {
                continue
            }
            var rect = blockRect(for: descriptor, allowLayout: !layoutManager.allowsNonContiguousLayout)
            guard rect.height > 0, rect.width > 0, rect.intersects(mountRect) else { continue }
            // Reflow replaces even unmounted attachments. Reapply each slot's
            // measured size or collapsed source when it comes back into range.
            if slots[i].needsLayoutSync {
                applySlotLayout(at: i, refreshFrames: false)
                rect = blockRect(for: descriptor, allowLayout: true)
            }
            candidates.append((i, rect, abs(rect.midY - visibleRect.midY)))
        }

        let selected = candidates.sorted {
            let lhsVisible = $0.rect.intersects(visibleRect)
            let rhsVisible = $1.rect.intersects(visibleRect)
            return lhsVisible == rhsVisible ? $0.distance < $1.distance : lhsVisible
        }.prefix(Self.maxMountedOverlays)
        let mountedIndices = Set(selected.map(\.index))

        for i in slots.indices where !mountedIndices.contains(i) {
            if let overlay = slots[i].overlayView {
                overlay.removeFromSuperview()
                slots[i].overlayView = nil
            }
        }

        let appearance = NSAppearance(named: theme.isDarkSurface ? .darkAqua : .aqua)
        for item in selected {
            let i = item.index
            let overlay: NSHostingView<MermaidDiagramCardView>
            if let existing = slots[i].overlayView {
                overlay = existing
            } else {
                let created = NSHostingView(rootView: MermaidDiagramCardView(
                    controller: self,
                    diagramID: slots[i].descriptor.id,
                    diagramNumber: slots[i].descriptor.index + 1,
                    state: slots[i].state,
                    showsSourceOverride: slots[i].showsSourceOverride,
                    theme: theme
                ))
                created.appearance = appearance
                created.setAccessibilityRole(.group)
                created.setAccessibilityLabel("Mermaid diagram \(slots[i].descriptor.index + 1)")
                textView.addSubview(created)
                slots[i].overlayView = created
                overlay = created
            }

            overlay.isHidden = false
            let target = slots[i].isShowingDiagram
                ? item.rect
                : NSRect(
                    x: item.rect.minX + 1,
                    y: item.rect.minY + 1,
                    width: max(0, item.rect.width - 2),
                    height: min(Self.sourceHeaderOverlayHeight, max(0, item.rect.height - 2))
                )
            let cur = overlay.frame
            if max(abs(cur.minX - target.minX), abs(cur.minY - target.minY), abs(cur.width - target.width), abs(cur.height - target.height)) > 0.5 {
                overlay.frame = target
            }
        }

        syncAccessibleOverlays(on: textView)
    }

    private func syncAccessibleOverlays(on textView: NeonInkTextView) {
        let mounted: [NSView] = slots.compactMap { slot in
            guard let overlay = slot.overlayView, !overlay.isHidden else { return nil }
            return overlay
        }
        let previousIDs = textView.accessibleOverlayViews.map(ObjectIdentifier.init)
        let currentIDs = mounted.map(ObjectIdentifier.init)
        if previousIDs != currentIDs {
            textView.accessibleOverlayViews = mounted
            NSAccessibility.post(element: textView, notification: .layoutChanged)
        }
        if mounted.isEmpty {
            textView.accessibleOverlayActions = nil
        } else {
            textView.accessibleOverlayActions = { [weak self] in
                self?.makeOverlayAccessibilityCustomActions() ?? []
            }
        }
    }

    @discardableResult
    func performOverlayAccessibilityAction(
        _ action: OverlayAccessibilityActionKind,
        for diagramID: String,
        expectedGeneration: UInt64
    ) -> Bool {
        guard generation == expectedGeneration,
              let textView,
              let slot = slot(for: diagramID),
              let overlay = slot.overlayView,
              !overlay.isHidden,
              overlay.superview === textView else {
            return false
        }

        switch action {
        case .showSource:
            guard slot.state.renderedImage != nil, !slot.showsSourceOverride else { return false }
            toggleSourceVisibility(for: diagramID)
            return true
        case .showDiagram:
            guard slot.state.renderedImage != nil, slot.showsSourceOverride else { return false }
            toggleSourceVisibility(for: diagramID)
            return true
        case .zoom:
            guard slot.state.renderedImage != nil else { return false }
            openZoomViewer(for: diagramID)
            return true
        case .retry:
            guard case .failed(let reason) = slot.state, reason != .emptySource else { return false }
            retryDiagram(for: diagramID)
            return true
        case .copySource:
            guard !slot.descriptor.source.isEmpty else { return false }
            copySource(for: diagramID)
            return true
        }
    }

    private func makeOverlayAccessibilityCustomActions() -> [NSAccessibilityCustomAction] {
        let expectedGeneration = generation
        var actions: [NSAccessibilityCustomAction] = []
        for slot in slots where slot.overlayView != nil && slot.overlayView?.isHidden == false {
            let diagramID = slot.descriptor.id
            let labelPrefix = "Mermaid diagram \(slot.descriptor.index + 1)"
            if slot.state.renderedImage != nil {
                let toggleKind: OverlayAccessibilityActionKind = slot.showsSourceOverride ? .showDiagram : .showSource
                let toggleName = slot.showsSourceOverride
                    ? "Show rendered \(labelPrefix)"
                    : "Show \(labelPrefix) source"
                actions.append(
                    NSAccessibilityCustomAction(name: toggleName) { [weak self] in
                        self?.performOverlayAccessibilityAction(
                            toggleKind,
                            for: diagramID,
                            expectedGeneration: expectedGeneration
                        ) ?? false
                    }
                )
                actions.append(
                    NSAccessibilityCustomAction(name: "Zoom \(labelPrefix)") { [weak self] in
                        self?.performOverlayAccessibilityAction(
                            .zoom,
                            for: diagramID,
                            expectedGeneration: expectedGeneration
                        ) ?? false
                    }
                )
            }
            if case .failed(let reason) = slot.state, reason != .emptySource {
                actions.append(
                    NSAccessibilityCustomAction(name: "Retry \(labelPrefix)") { [weak self] in
                        self?.performOverlayAccessibilityAction(
                            .retry,
                            for: diagramID,
                            expectedGeneration: expectedGeneration
                        ) ?? false
                    }
                )
            }
            if !slot.descriptor.source.isEmpty {
                actions.append(
                    NSAccessibilityCustomAction(name: "Copy \(labelPrefix) source") { [weak self] in
                        self?.performOverlayAccessibilityAction(
                            .copySource,
                            for: diagramID,
                            expectedGeneration: expectedGeneration
                        ) ?? false
                    }
                )
            }
        }
        return actions
    }

    // MARK: - Helpers

    private func makeRequest(
        for descriptor: RenderedMermaidDiagram,
        key: SyncKey,
        priority: MermaidRenderPriority
    ) -> MermaidSnapshotRequest {
        MermaidSnapshotRequest(
            source: descriptor.source,
            theme: key.themeStyle,
            targetWidth: CGFloat(key.requestWidth),
            scale: CGFloat(key.scalePercent) / 100.0,
            priority: priority,
            scopeID: scopeID,
            generation: generation
        )
    }

    private func configureZoom(_ zoom: MermaidDiagramZoomWindowController, for slot: Slot, origin: DiagramWindowOrigin?) {
        guard let theme = syncKey?.theme else { return }
        zoom.configure(
            diagramID: slot.descriptor.id,
            title: origin?.title ?? "Diagram \(slot.descriptor.index + 1)",
            subtitle: origin?.subtitle,
            source: slot.descriptor.source,
            image: slot.state.renderedImage,
            themeSnapshot: theme,
            initiallyShowSource: !slot.isShowingDiagram
        )
    }

    private func updateZoomWindowIfActive(for slot: Slot) {
        guard let zoom = zoomWindowController,
              zoom.activeDiagramID == slot.descriptor.id,
              zoom.window?.isVisible == true,
              let theme = syncKey?.theme else { return }
        zoom.updateDiagram(image: slot.state.renderedImage, themeSnapshot: theme)
    }

    private func refreshCard(at i: Int) {
        guard slots.indices.contains(i), let overlay = slots[i].overlayView, let theme = syncKey?.theme else { return }
        overlay.appearance = NSAppearance(named: theme.isDarkSurface ? .darkAqua : .aqua)
        overlay.rootView = MermaidDiagramCardView(
            controller: self,
            diagramID: slots[i].descriptor.id,
            diagramNumber: slots[i].descriptor.index + 1,
            state: slots[i].state,
            showsSourceOverride: slots[i].showsSourceOverride,
            theme: theme
        )
    }

    private func currentVisibleRect() -> NSRect? {
        guard let scrollView, let textView else { return nil }
        let clip = scrollView.contentView.bounds
        return (clip.height > 1 && clip.width > 1)
            ? clip
            : NSRect(
                x: 0,
                y: 0,
                width: max(320, scrollView.bounds.width, textView.bounds.width),
                height: max(320, scrollView.bounds.height)
            )
    }

    private func candidateCharacterWindow(for rect: NSRect) -> Range<Int>? {
        guard let textView, let layoutManager, let container = textView.textContainer,
              layoutManager.allowsNonContiguousLayout else { return nil }
        let o = textView.textContainerOrigin
        let local = NSRect(
            x: max(0, rect.minX - o.x),
            y: max(0, rect.minY - o.y),
            width: max(1, rect.width),
            height: max(1, rect.height)
        )
        var glyphs = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: local, in: container)
        if glyphs.length == 0 || glyphs.location == NSNotFound, let visible = currentVisibleRect() {
            // A jump can arrive before AppKit draws the destination viewport.
            layoutManager.ensureLayout(forBoundingRect: visible.offsetBy(dx: -o.x, dy: -o.y), in: container)
            glyphs = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: local, in: container)
        }
        guard glyphs.location != NSNotFound, glyphs.length > 0 else { return 0..<0 }
        let chars = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        guard chars.location != NSNotFound else { return nil }
        let lower = max(0, chars.location - 4_096)
        let upper = max(NSMaxRange(chars) + 4_096, 8_192)
        return lower..<upper
    }

    private func viewportMetrics(fallbackWidth: CGFloat) -> (width: Int, scalePercent: Int) {
        let containerWidth = textView?.textContainer?.size.width
        let validContainerWidth = containerWidth.flatMap { ($0.isFinite && $0 >= 120 && $0 <= 16_384) ? $0 : nil }
        let cardWidth = validContainerWidth ?? max(280, fallbackWidth.isFinite ? fallbackWidth : 640)
        let rawScale = textView?.window?.backingScaleFactor
            ?? scrollView?.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        return Self.clampedRequestMetrics(rawWidth: cardWidth - 28, rawScale: rawScale)
    }

    static func clampedRequestMetrics(rawWidth: CGFloat, rawScale: CGFloat) -> (width: Int, scalePercent: Int) {
        let finiteScale = (rawScale.isFinite && rawScale > 0) ? rawScale : 2.0
        let clampedScale = min(max(finiteScale, minRequestScale), maxRequestScale)
        let scalePercent = Int((clampedScale * 100).rounded())
        let effectiveScale = CGFloat(scalePercent) / 100.0
        let maxLogical = min(maxRequestWidth, floor(CGFloat(MermaidSnapshotConfiguration.maxPixelDimension) / effectiveScale))
        let finiteWidth = (rawWidth.isFinite && rawWidth > 0) ? rawWidth : 640
        let clampedWidth = min(max(minRequestWidth, finiteWidth.rounded()), max(minRequestWidth, maxLogical))
        return (Int(clampedWidth), scalePercent)
    }

    private func measureRect(_ range: NSRange, allowLayout: Bool) -> NSRect {
        guard let textView, let layoutManager, let container = textView.textContainer,
              let storage = textView.textStorage, NSMaxRange(range) <= storage.length else { return .zero }
        if allowLayout { layoutManager.ensureLayout(forCharacterRange: range) }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return glyphs.length > 0 ? layoutManager.boundingRect(forGlyphRange: glyphs, in: container) : .zero
    }

    private func blockRect(for descriptor: RenderedMermaidDiagram, allowLayout: Bool) -> NSRect {
        guard let textView, let container = textView.textContainer else { return .zero }
        let rect = measureRect(descriptor.range, allowLayout: allowLayout)
        guard rect.height > 0 else { return .zero }
        let o = textView.textContainerOrigin
        return NSRect(x: o.x + 2, y: rect.minY + o.y - 6, width: max(rect.width, container.size.width - 4), height: rect.height + 12)
    }

    static func targetCardHeight(for imageSize: CGSize, contentWidth: CGFloat) -> CGFloat {
        let innerW = max(minRequestWidth, contentWidth - 28)
        let (safeW, safeH) = (max(1, imageSize.width.isFinite ? imageSize.width : innerW), max(1, imageSize.height.isFinite ? imageSize.height : 200))
        return min(max(140, ceil(safeH * min(1.0, innerW / safeW)) + headerBarHeight + 28), 560)
    }
}
