import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

// MARK: - Inline Diagram Overlay Card

struct MermaidDiagramCardView: View {
    weak var controller: MermaidReaderController?
    let diagramID: String
    let diagramNumber: Int
    let state: MermaidDiagramRenderState
    let showsSourceOverride: Bool
    let theme: ResolvedThemeSnapshot

    @State private var copied = false

    private var showingDiagram: Bool { state.renderedImage != nil && !showsSourceOverride }

    private var statusText: String? {
        switch state {
        case .pending: "Queued"
        case .loading: "Loading diagram…"
        case .rendered where showsSourceOverride: "Source"
        case .rendered: nil
        case .failed(.sourceTooLarge): "Too large — showing source"
        case .failed: "Showing source"
        }
    }

    private var canRetry: Bool {
        if case .failed(let reason) = state { reason != .emptySource } else { false }
    }

    var body: some View {
        let colors = theme.colors
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text("MERMAID")
                        .font(.system(size: max(10, CGFloat(theme.typography.fontSize) * 0.72), weight: .semibold, design: .monospaced))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                    if case .pending = state {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                    }
                    if case .loading = state {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                    }
                    if let statusText {
                        Text(statusText)
                            .font(.caption2)
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    statusText.map { "Mermaid diagram \(diagramNumber), \($0)" }
                        ?? "Mermaid diagram \(diagramNumber)"
                )
                .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 4)

                ViewThatFits(in: .horizontal) {
                    headerActionButtons(compact: false)
                    headerActionButtons(compact: true)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: showingDiagram ? MermaidReaderController.headerBarHeight : MermaidReaderController.sourceHeaderOverlayHeight)

            if showingDiagram, let image = state.renderedImage {
                Rectangle().fill(colors.border.swiftUIColor.opacity(0.35)).frame(height: 1)
                // The header's Zoom button is the keyboard and accessibility target.
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(10).contentShape(Rectangle())
                    .onTapGesture { controller?.openZoomViewer(for: diagramID) }
                    .help("Click to zoom and pan diagram")
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(colors.codeBackground.swiftUIColor)
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: showingDiagram ? 8 : 7,
                bottomLeadingRadius: showingDiagram ? 8 : 0,
                bottomTrailingRadius: showingDiagram ? 8 : 0,
                topTrailingRadius: showingDiagram ? 8 : 7
            )
        )
        .overlay { if showingDiagram { RoundedRectangle(cornerRadius: 8).stroke(colors.border.swiftUIColor.opacity(0.6), lineWidth: 1) } }
        .environment(\.colorScheme, theme.isDarkSurface ? .dark : .light)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
        }
    }

    @ViewBuilder
    private func headerActionButtons(compact: Bool) -> some View {
        let buttons = HStack(spacing: 6) {
            if state.renderedImage != nil {
                Button(
                    showsSourceOverride ? "Diagram" : "Source",
                    systemImage: "chevron.left.forwardslash.chevron.right"
                ) {
                    controller?.toggleSourceVisibility(for: diagramID)
                }
                .help(showsSourceOverride ? "Show rendered diagram" : "Show Mermaid source")
                .accessibilityLabel(showsSourceOverride ? "Show rendered Mermaid diagram" : "Show Mermaid source")
                .accessibilityValue(showsSourceOverride ? "Showing source" : "Showing diagram")
            }
            if canRetry {
                Button("Retry", systemImage: "arrow.clockwise") {
                    controller?.retryDiagram(for: diagramID)
                }
                .help("Try loading the diagram again")
                .accessibilityLabel("Try loading the diagram again")
            }
            Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                controller?.copySource(for: diagramID)
                copied = true
            }
            .help("Copy Mermaid source")
            .accessibilityLabel("Copy Mermaid source")
            .accessibilityValue(copied ? "Copied" : "")
            if state.renderedImage != nil {
                Button("Zoom", systemImage: "arrow.up.left.and.arrow.down.right") {
                    controller?.openZoomViewer(for: diagramID)
                }
                .help("Open zoom and pan view")
                .accessibilityLabel("Zoom Mermaid diagram")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .fixedSize()

        if compact {
            buttons.labelStyle(.iconOnly)
        } else {
            buttons.labelStyle(.titleAndIcon)
        }
    }
}

// MARK: - Native Zoom / Pan / Source / Fullscreen Window

@MainActor
final class MermaidDiagramZoomWindowController: NSWindowController, NSWindowDelegate {
    struct ZoomState {
        var diagramID: String?
        var source = ""
        var image: NSImage?
        var theme = AppearancePreferences.default.snapshot(for: .light)
        var isShowingSource = false
        var zoomPercent = 100
    }

    var showInDocument: (() -> Void)?
    var onClosed: (() -> Void)?
    private(set) var state = ZoomState()
    var activeDiagramID: String? { state.diagramID }
    var isShowingSource: Bool { state.isShowingSource }
    var currentMagnification: CGFloat { imageScrollView.magnification }

    private var configurationGeneration: UInt64 = 0
    private let imageScrollView: NSScrollView
    private let canvasView = MermaidPannableImageView()
    private let contentHost: NSHostingView<MermaidZoomWindowBody>
    private var magnificationObserver: NSObjectProtocol?

    init() {
        let scrollView = NSScrollView()
        self.imageScrollView = scrollView
        self.contentHost = NSHostingView(rootView: MermaidZoomWindowBody(state: ZoomState(), scrollView: scrollView))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        imageScrollView.contentView = CenteredDiagramClipView()
        imageScrollView.hasVerticalScroller = true
        imageScrollView.hasHorizontalScroller = true
        imageScrollView.autohidesScrollers = true
        imageScrollView.allowsMagnification = true
        imageScrollView.minMagnification = 0.25
        imageScrollView.maxMagnification = 6.0
        imageScrollView.drawsBackground = true
        imageScrollView.documentView = canvasView
        imageScrollView.setAccessibilityLabel("Mermaid diagram zoom canvas")
        canvasView.onKeyCommand = { [weak self] event in self?.handleKeyEvent(event) ?? false }
        canvasView.onAccessibilityAction = { [weak self] action, expectedGeneration in
            self?.performCanvasAccessibilityAction(action, expectedGeneration: expectedGeneration) ?? false
        }
        // An NSHostingView used as the window's content view can replace its
        // minimum size with the toolbar's width and a zero-height diagram.
        let container = NSView(frame: window.contentLayoutRect)
        contentHost.frame = container.bounds
        contentHost.autoresizingMask = [.width, .height]
        container.addSubview(contentHost)
        window.contentView = container
        window.minSize = NSSize(width: 480, height: 340)

        magnificationObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveMagnifyNotification,
            object: imageScrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshContent()
                NSAccessibility.post(element: self.canvasView, notification: .valueChanged)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit { if let magnificationObserver { NotificationCenter.default.removeObserver(magnificationObserver) } }

    /// The close button and Command-W can bypass NSWindowController.close().
    func windowWillClose(_ notification: Notification) {
        invalidateDiagram()
    }

    override func close() {
        // A configured but already hidden window may send no close notification.
        invalidateDiagram()
        super.close()
    }

    private func invalidateDiagram() {
        guard state.diagramID != nil else { return }
        configurationGeneration &+= 1
        canvasView.actionGeneration = configurationGeneration
        state = ZoomState()
        showInDocument = nil
        onClosed?()
        onClosed = nil
        canvasView.image = nil
        refreshContent()
    }

    func configure(
        diagramID: String,
        title: String,
        subtitle: String? = nil,
        source: String,
        image: NSImage?,
        themeSnapshot: ResolvedThemeSnapshot,
        initiallyShowSource: Bool
    ) {
        configurationGeneration &+= 1
        canvasView.actionGeneration = configurationGeneration
        state = ZoomState(
            diagramID: diagramID,
            source: source,
            image: image,
            theme: themeSnapshot,
            isShowingSource: initiallyShowSource || image == nil
        )
        window?.title = title
        window?.subtitle = subtitle ?? ""
        let name = subtitle.map { "\(title) — \($0)" } ?? title
        window?.setAccessibilityLabel(name)
        canvasView.setAccessibilityLabel(name)
        imageScrollView.isHidden = state.isShowingSource
        updateCanvasImage(image)
        applyTheme(themeSnapshot)
        if !state.isShowingSource {
            fitDiagramToWindow()
        } else if window?.firstResponder === canvasView {
            window?.makeFirstResponder(nil)
        }
    }

    func updateDiagram(image: NSImage?, themeSnapshot: ResolvedThemeSnapshot) {
        state.image = image
        updateCanvasImage(image)
        if image == nil {
            state.isShowingSource = true
            imageScrollView.isHidden = true
            if window?.firstResponder === canvasView {
                window?.makeFirstResponder(nil)
            }
        }
        applyTheme(themeSnapshot)
    }

    func present(relativeTo parentWindow: NSWindow?) {
        guard let window else { return }
        if !window.isVisible {
            if let p = parentWindow {
                window.setFrameOrigin(NSPoint(x: p.frame.midX - window.frame.width / 2, y: p.frame.midY - window.frame.height / 2))
            } else {
                window.center()
            }
        }
        imageScrollView.isHidden = state.isShowingSource || state.image == nil
        window.makeKeyAndOrderFront(nil)
        if !window.subtitle.isEmpty {
            NSApp.changeWindowsItem(window, title: "\(window.title) — \(window.subtitle)", filename: false)
        }
        contentHost.layoutSubtreeIfNeeded()
        if !state.isShowingSource, state.image != nil {
            fitDiagramToWindow()
            window.makeFirstResponder(canvasView)
        }
    }

    func applyTheme(_ snapshot: ResolvedThemeSnapshot) {
        state.theme = snapshot
        let appearance = NSAppearance(named: snapshot.isDarkSurface ? .darkAqua : .aqua)
        window?.appearance = appearance
        window?.contentView?.appearance = appearance
        imageScrollView.appearance = appearance
        window?.backgroundColor = snapshot.colors.readerBackground.nsColor
        imageScrollView.backgroundColor = snapshot.colors.readerBackground.nsColor
        refreshContent()
    }

    func zoomIn() { setMagnification(imageScrollView.magnification * 1.25) }
    func zoomOut() { setMagnification(imageScrollView.magnification / 1.25) }
    func resetActualSize() { setMagnification(1.0) }

    func fitDiagramToWindow() {
        imageScrollView.layoutSubtreeIfNeeded()
        guard let image = state.image, image.size.width > 0, image.size.height > 0,
              imageScrollView.contentSize.width > 40, imageScrollView.contentSize.height > 40 else { setMagnification(1.0); return }
        let vp = imageScrollView.contentSize
        let scale = min((vp.width - 48) / image.size.width, (vp.height - 48) / image.size.height)
        setMagnification(min(max(scale, imageScrollView.minMagnification), 2.0))
        let clip = imageScrollView.contentView
        clip.scroll(to: NSPoint(x: canvasView.frame.midX - clip.bounds.width / 2, y: canvasView.frame.midY - clip.bounds.height / 2))
        imageScrollView.reflectScrolledClipView(clip)
    }

    func setMagnification(_ value: CGFloat) {
        guard value.isFinite, value > 0 else { return }
        let clamped = min(max(value, imageScrollView.minMagnification), imageScrollView.maxMagnification)
        let changed = abs(imageScrollView.magnification - clamped) > 0.0001
        imageScrollView.magnification = clamped
        refreshContent()
        if changed {
            NSAccessibility.post(element: canvasView, notification: .valueChanged)
        }
    }

    private func performCanvasAccessibilityAction(
        _ action: MermaidPannableImageView.AccessibilityAction,
        expectedGeneration: UInt64
    ) -> Bool {
        guard expectedGeneration == configurationGeneration, state.diagramID != nil else {
            return false
        }
        switch action {
        case .panLeft:
            guard !state.isShowingSource, !imageScrollView.isHidden, state.image != nil else { return false }
            panBy(dx: -48, dy: 0)
            return true
        case .panRight:
            guard !state.isShowingSource, !imageScrollView.isHidden, state.image != nil else { return false }
            panBy(dx: 48, dy: 0)
            return true
        case .panUp:
            guard !state.isShowingSource, !imageScrollView.isHidden, state.image != nil else { return false }
            panBy(dx: 0, dy: -48)
            return true
        case .panDown:
            guard !state.isShowingSource, !imageScrollView.isHidden, state.image != nil else { return false }
            panBy(dx: 0, dy: 48)
            return true
        case .zoomIn:
            guard !state.isShowingSource, !imageScrollView.isHidden, state.image != nil else { return false }
            zoomIn()
            return true
        case .zoomOut:
            guard !state.isShowingSource, !imageScrollView.isHidden, state.image != nil else { return false }
            zoomOut()
            return true
        case .fitToWindow:
            guard !state.isShowingSource, !imageScrollView.isHidden, state.image != nil else { return false }
            fitDiagramToWindow()
            return true
        case .actualSize:
            guard !state.isShowingSource, !imageScrollView.isHidden, state.image != nil else { return false }
            resetActualSize()
            return true
        case .toggleSource:
            guard state.image != nil else { return false }
            toggleSourceView()
            return true
        case .copySource:
            guard !state.source.isEmpty else { return false }
            copySource()
            return true
        }
    }

    func panBy(dx: CGFloat, dy: CGFloat) {
        guard dx.isFinite, dy.isFinite else { return }
        let clip = imageScrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x + dx, y: clip.bounds.origin.y - dy))
        imageScrollView.reflectScrolledClipView(clip)
    }

    func toggleSourceView() {
        guard state.image != nil else { return }
        state.isShowingSource.toggle()
        if state.isShowingSource {
            imageScrollView.isHidden = true
            if window?.firstResponder === canvasView { window?.makeFirstResponder(nil) }
            refreshContent()
        } else {
            // Unhide the scroll view before requesting first responder so AppKit accepts canvas focus.
            imageScrollView.isHidden = false
            refreshContent()
            contentHost.layoutSubtreeIfNeeded()
            window?.makeFirstResponder(canvasView)
        }
    }

    func copySource() {
        guard state.diagramID != nil else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(state.source, forType: .string)
    }

    func toggleFullScreen() { window?.toggleFullScreen(nil) }

    func dismissOrExitFullScreen() {
        guard let window else { return }
        if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) } else { close() }
    }

    func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard !state.isShowingSource, state.image != nil else { return false }
        // Arrow events carry numericPad and function flags on Mac keyboards.
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods.isEmpty {
            switch event.keyCode {
            case 123: panBy(dx: -48, dy: 0); return true
            case 124: panBy(dx: 48, dy: 0); return true
            case 125: panBy(dx: 0, dy: 48); return true
            case 126: panBy(dx: 0, dy: -48); return true
            default: break
            }
        }
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        if key == "=" || key == "+", mods.isEmpty || mods == .shift || mods == .command || mods == [.command, .shift] {
            zoomIn()
            return true
        }
        if key == "-", mods.isEmpty || mods == .command {
            zoomOut()
            return true
        }
        if key == "0", mods.isEmpty || mods == .command {
            fitDiagramToWindow()
            return true
        }
        if key == "1", mods.isEmpty || mods == .command {
            resetActualSize()
            return true
        }
        if key == "c", mods == .command {
            copySource()
            return true
        }
        return false
    }

    private func updateCanvasImage(_ image: NSImage?) {
        canvasView.image = image
        canvasView.frame = NSRect(
            origin: .zero,
            size: image.map { NSSize(width: ceil($0.size.width), height: ceil($0.size.height)) }
                ?? NSSize(width: 320, height: 240)
        )
    }

    private func refreshContent() {
        state.zoomPercent = Int((imageScrollView.magnification * 100).rounded())
        contentHost.rootView = MermaidZoomWindowBody(controller: self, state: state, scrollView: imageScrollView)
    }
}

private struct MermaidZoomWindowBody: View {
    weak var controller: MermaidDiagramZoomWindowController?
    let state: MermaidDiagramZoomWindowController.ZoomState
    let scrollView: NSScrollView

    @State private var copied = false
    @State private var isCompactToolbar = false

    private nonisolated static let compactToolbarThreshold: CGFloat = 800

    var body: some View {
        let showSource = state.isShowingSource || state.image == nil
        VStack(spacing: 0) {
            toolbarRow(showSource: showSource, compact: isCompactToolbar)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .frame(height: 42)
                .background(state.theme.colors.sidebarBackground.swiftUIColor)
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width > 0 && proxy.size.width < Self.compactToolbarThreshold
                } action: { compact in
                    if isCompactToolbar != compact {
                        isCompactToolbar = compact
                    }
                }

            Rectangle().fill(state.theme.colors.border.swiftUIColor.opacity(0.6)).frame(height: 1)

            ZStack {
                MermaidAppKitViewHost(view: scrollView, isHidden: showSource)
                    .opacity(showSource ? 0 : 1)
                    .allowsHitTesting(!showSource)
                    .accessibilityHidden(showSource)
                if showSource {
                    ScrollView {
                        Text(state.source)
                            .font(.system(size: max(11, CGFloat(state.theme.typography.fontSize) * 0.9), design: .monospaced))
                            .foregroundStyle(state.theme.colors.text.swiftUIColor)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(20)
                            // Leave the source itself as the static text's spoken value.
                            .accessibilityHint("Mermaid diagram source")
                    }
                    .background(state.theme.colors.codeBackground.swiftUIColor)
                }
            }
        }
        .environment(\.colorScheme, state.theme.isDarkSurface ? .dark : .light)
        .onExitCommand { controller?.dismissOrExitFullScreen() }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
        }
    }

    private func toolbarRow(showSource: Bool, compact: Bool) -> some View {
        HStack(spacing: 6) {
            Group {
                Button { controller?.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                    .accessibilityLabel("Zoom out")
                    .help("Zoom out (-)")
                    .keyboardShortcut("-", modifiers: [])
                Text("\(state.zoomPercent)%")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(state.theme.colors.mutedText.swiftUIColor)
                    .frame(minWidth: 44)
                    .accessibilityLabel("Zoom level")
                    .accessibilityValue("\(state.zoomPercent)%")
                Button { controller?.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                    .accessibilityLabel("Zoom in")
                    .help("Zoom in (+)")
                    .keyboardShortcut("+", modifiers: [])
                Button("Fit") { controller?.fitDiagramToWindow() }
                    .help("Fit to window (0)")
                    .accessibilityLabel("Fit diagram to window")
                    .keyboardShortcut("0", modifiers: [])
                Button("100%") { controller?.resetActualSize() }
                    .help("Actual size (1)")
                    .accessibilityLabel("Actual size, 100%")
                    .keyboardShortcut("1", modifiers: [])
            }
            .disabled(showSource)
            .fixedSize()

            Spacer(minLength: 8)

            trailingToolbarButtons(showSource: showSource, compact: compact)
        }
    }

    @ViewBuilder
    private func trailingToolbarButtons(showSource: Bool, compact: Bool) -> some View {
        let buttons = HStack(spacing: 6) {
            if let show = controller?.showInDocument {
                Button("Show in Document", systemImage: "arrow.up.backward.square", action: show)
                    .help("Show in Document").accessibilityLabel("Show in Document")
            }
            Button(
                showSource ? "Diagram" : "Source",
                systemImage: "chevron.left.forwardslash.chevron.right"
            ) {
                controller?.toggleSourceView()
            }
            .disabled(state.image == nil)
            .help("Toggle source view (S)")
            .accessibilityLabel(showSource ? "Show rendered diagram" : "Show Mermaid source")
            .accessibilityValue(showSource ? "Showing source" : "Showing diagram")
            .keyboardShortcut("s", modifiers: [])

            Button(copied ? "Copied" : "Copy Source", systemImage: copied ? "checkmark" : "doc.on.doc") {
                controller?.copySource()
                copied = true
            }
            .help("Copy Mermaid source")
            .accessibilityLabel("Copy Mermaid source")
            .accessibilityValue(copied ? "Copied" : "")

            Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                controller?.toggleFullScreen()
            }
            .help("Toggle full screen (F)")
            .accessibilityLabel("Toggle full screen")
            .keyboardShortcut("f", modifiers: [])
        }
        .fixedSize()

        if compact {
            buttons.labelStyle(.iconOnly)
        } else {
            buttons.labelStyle(.titleAndIcon)
        }
    }
}

private struct MermaidAppKitViewHost: NSViewRepresentable {
    let view: NSView
    let isHidden: Bool

    func makeNSView(context: Context) -> NSView {
        view.isHidden = isHidden
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if nsView.isHidden != isHidden {
            nsView.isHidden = isHidden
        }
    }
}

@MainActor
private final class MermaidPannableImageView: NSImageView {
    enum AccessibilityAction {
        case panLeft, panRight, panUp, panDown
        case zoomIn, zoomOut, fitToWindow, actualSize
        case toggleSource, copySource
    }

    var onKeyCommand: ((NSEvent) -> Bool)?
    var onAccessibilityAction: ((AccessibilityAction, UInt64) -> Bool)?
    var actionGeneration: UInt64 = 0
    private var dragStart: (point: NSPoint, origin: NSPoint)?
    private var hasPushedClosedHandCursor = false

    override var acceptsFirstResponder: Bool { true }

    override var focusRingMaskBounds: NSRect {
        bounds.width > 4 && bounds.height > 4 ? bounds.insetBy(dx: 2, dy: 2) : bounds
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageScaling = .scaleNone
        imageAlignment = .alignCenter
        focusRingType = .default
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Mermaid diagram")
        setAccessibilityHelp(
            "Drag or use arrow keys to pan, pinch or press plus and minus to zoom, 0 to fit, 1 for actual size, S to toggle source."
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func drawFocusRingMask() {
        let rect = focusRingMaskBounds
        guard !rect.isEmpty else { return }
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        noteFocusRingMaskChanged()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        noteFocusRingMaskChanged()
        return true
    }

    override func accessibilityValue() -> Any? {
        let mag = enclosingScrollView?.magnification ?? 1.0
        return "\(Int((mag * 100).rounded()))% zoom"
    }

    override func accessibilityPerformIncrement() -> Bool {
        guard !isHiddenOrHasHiddenAncestor else { return false }
        return onAccessibilityAction?(.zoomIn, actionGeneration) ?? false
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard !isHiddenOrHasHiddenAncestor else { return false }
        return onAccessibilityAction?(.zoomOut, actionGeneration) ?? false
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let expectedGeneration = actionGeneration
        let specs: [(String, AccessibilityAction)] = [
            ("Pan left", .panLeft),
            ("Pan right", .panRight),
            ("Pan up", .panUp),
            ("Pan down", .panDown),
            ("Zoom in", .zoomIn),
            ("Zoom out", .zoomOut),
            ("Fit to window", .fitToWindow),
            ("Actual size", .actualSize),
            ("Toggle source", .toggleSource),
            ("Copy source", .copySource)
        ]
        return specs.map { name, action in
            NSAccessibilityCustomAction(name: name) { [weak self] in
                self?.onAccessibilityAction?(action, expectedGeneration) ?? false
            }
        }
    }

    override func resetCursorRects() { super.resetCursorRects(); addCursorRect(bounds, cursor: .openHand) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            endDragIfNeeded()
        }
    }

    override func keyDown(with event: NSEvent) {
        if !isHiddenOrHasHiddenAncestor, onKeyCommand?(event) == true { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !isHiddenOrHasHiddenAncestor, window?.firstResponder === self, onKeyCommand?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let origin = enclosingScrollView?.contentView.bounds.origin else { return }
        endDragIfNeeded()
        dragStart = (event.locationInWindow, origin)
        NSCursor.closedHand.push()
        hasPushedClosedHandCursor = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let scrollView = enclosingScrollView, let start = dragStart else { return }
        let mag = max(0.25, scrollView.magnification)
        let current = event.locationInWindow
        scrollView.contentView.scroll(to: NSPoint(
            x: start.origin.x + (start.point.x - current.x) / mag,
            y: start.origin.y + (start.point.y - current.y) / mag
        ))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    override func mouseUp(with event: NSEvent) {
        endDragIfNeeded()
    }

    private func endDragIfNeeded() {
        dragStart = nil
        if hasPushedClosedHandCursor {
            hasPushedClosedHandCursor = false
            NSCursor.pop()
        }
    }
}

/// Keep both margins equal whenever the diagram fits along an axis.
private final class CenteredDiagramClipView: NSClipView {
    override func scroll(to newOrigin: NSPoint) {
        // Programmatic scrolling needs the same centering as magnification.
        super.scroll(to: constrainBoundsRect(NSRect(origin: newOrigin, size: bounds.size)).origin)
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        guard let frame = documentView?.frame else { return constrained }
        if constrained.width > frame.width { constrained.origin.x = frame.midX - constrained.width / 2 }
        if constrained.height > frame.height { constrained.origin.y = frame.midY - constrained.height / 2 }
        return constrained
    }
}
