import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI
import WebKit

/// A retained revision contains the standalone HTML file, not its adjacent library files.
/// Load its exact text in memory. The synthetic file URL only scopes the existing
/// WebKit rules. No file is created and neither pane has a library read grant.
@MainActor
final class ReportRevisionPreview {
    let webView: IsolatedHTMLWebView
    let isolation: IsolatedHTMLPreviewController
    let documentURL: URL
    let revision: String
    private static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("NeonInk-HTML-\(UUID().uuidString)", isDirectory: true)

    init(source: String, revision: String, policy: HTMLPreviewJavaScriptPolicy) {
        self.revision = revision
        documentURL = Self.root.appendingPathComponent("\(UUID().uuidString).html")
        webView = IsolatedHTMLWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: policy))
        isolation = IsolatedHTMLPreviewController(navigationLoadHandler: { view, url, _ in
            view.loadHTMLString(source, baseURL: url)
        }, javaScriptPolicy: policy)
        webView.setAccessibilityLabel("HTML preview · \(revision)")
        webView.allowsBackForwardNavigationGestures = false
        isolation.attach(webView: webView)
    }

    func start() {
        isolation.load(documentURL: documentURL, libraryRootURL: Self.root, contentRevision: revision)
    }
}

enum ReportSide: Int, CaseIterable { case prior, current }

@MainActor @Observable
final class ReportLayout {
    var prefersSplit = true
    var linked = true
    var side = ReportSide.current
}

struct ReportComparisonView: View {
    let priorText: String
    let currentText: String
    let priorLabel: String
    let currentLabel: String
    let priorID: String?
    let currentID: String?
    let active: Bool
    let showSource: () -> Void
    @AppStorage(HTMLPreviewPreferences.javaScriptEnabledKey) private var scripts = HTMLPreviewPreferences.defaultJavaScriptEnabled
    @State private var layout = ReportLayout()
    @State private var failed = false

    var body: some View {
        GeometryReader { geometry in
            let fits = geometry.size.width >= 840
            let split = fits && layout.prefersSplit
            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    if fits {
                        Picker("Preview layout", selection: $layout.prefersSplit) {
                            Text("One at a time").tag(false)
                            Text("Side by side").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    } else {
                        revisionPicker
                    }
                    Spacer()
                    Label(scripts ? "Scripts on" : "Scripts off", systemImage: "lock.shield")
                        .help("The HTML script setting applies to both versions. Network access is blocked.")
                    Toggle("Link scrolling", isOn: $layout.linked)
                        .help("Keep both revisions at the same reading position")
                }.padding(.horizontal, 16).padding(.vertical, 10)
                if split {
                    HStack(spacing: 0) {
                        Text(priorLabel).help(priorID ?? priorLabel).frame(maxWidth: .infinity)
                        Text(currentLabel).help(currentID ?? currentLabel).frame(maxWidth: .infinity)
                    }.font(.callout.weight(.medium)).padding(.bottom, 9)
                } else if fits {
                    revisionPicker.padding(.bottom, 9)
                }
                Divider()
                if failed {
                    ContentUnavailableView {
                        Label("HTML preview unavailable", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("Couldn’t open the HTML preview. You can still compare the source.")
                    } actions: {
                        Button("Compare Source", action: showSource)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ReportPairSurface(priorText: priorText, currentText: currentText, priorLabel: priorLabel, currentLabel: currentLabel,
                                      policy: HTMLPreviewJavaScriptPolicy(isEnabled: scripts), preferences: layout,
                                      active: active, linked: layout.linked, singleSide: split ? nil : layout.side, onFailure: { failed = true })
                        .id(scripts)
                        .overlay { if split { Rectangle().fill(.separator).frame(width: 1) } }
                }
            }
        }.onChange(of: scripts) { failed = false }
    }

    private var revisionPicker: some View {
        Picker("Revision", selection: $layout.side) {
            Text(priorLabel).tag(ReportSide.prior)
            Text(currentLabel).tag(ReportSide.current)
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize()
        .help(layout.side == .prior ? priorID ?? priorLabel : currentID ?? currentLabel)
    }

    static func sourceLabel(count: Int) -> String {
        count == 0 ? "Compare Source" : "\(count) source \(count == 1 ? "change" : "changes")"
    }
}

private struct ReportPairSurface: NSViewRepresentable {
    let priorText: String
    let currentText: String
    let priorLabel: String
    let currentLabel: String
    let policy: HTMLPreviewJavaScriptPolicy
    let preferences: ReportLayout
    let active: Bool
    let linked: Bool
    let singleSide: ReportSide?
    let onFailure: () -> Void

    func makeNSView(context: Context) -> ReportPairHost {
        let host = ReportPairHost(prior: ReportRevisionPreview(source: priorText, revision: priorLabel, policy: policy),
                                  current: ReportRevisionPreview(source: currentText, revision: currentLabel, policy: policy), preferences: preferences)
        host.start(onFailure: onFailure)
        return host
    }

    func updateNSView(_ host: ReportPairHost, context: Context) {
        host.update(singleSide: singleSide, active: active, linked: linked)
    }

    static func dismantleNSView(_ host: ReportPairHost, coordinator: Void) {
        host.stop()
    }
}

/// Scroll linkage only transfers a clamped fraction after a local input event.
/// No page message handlers, document text, script callbacks or idle polling.
@MainActor
final class ReportPairHost: NSView {
    let preferences: ReportLayout
    private let panes: [ReportRevisionPreview]
    private var singleSide: ReportSide?
    private var wasLinked = true
    private var monitor: Any?
    private var syncTask: Task<Void, Never>?
    private var lastInput = ContinuousClock.now
    private var inputSide = ReportSide.current
    private let world = WKContentWorld.world(name: "app.neonink.comparisonScroll")

    init(prior: ReportRevisionPreview, current: ReportRevisionPreview, preferences: ReportLayout = ReportLayout()) {
        self.preferences = preferences
        panes = [prior, current]
        super.init(frame: .zero)
        for pane in panes { addSubview(pane.webView) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        for side in ReportSide.allCases {
            let view = panes[side.rawValue].webView
            view.frame = singleSide == nil
                ? CGRect(x: CGFloat(side.rawValue) * bounds.width / 2, y: 0, width: bounds.width / 2, height: bounds.height)
                : bounds
            view.isHidden = singleSide != nil && singleSide != side
        }
    }

    func start(onFailure: @escaping () -> Void) {
        for pane in panes {
            pane.isolation.onStateChange = { state in
                if case .failed = state { onFailure() }
            }
            pane.isolation.onNavigationDidFail = { _ in onFailure() }
            pane.start()
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.receive(event) }
            return event
        }
    }

    func update(singleSide: ReportSide?, active: Bool = true, linked: Bool) {
        let resume = isHidden || !wasLinked
        isHidden = !active
        if !active || !linked { syncTask?.cancel(); syncTask = nil }
        let old = self.singleSide
        wasLinked = linked
        self.singleSide = singleSide
        needsLayout = true
        if active, linked, resume || old != singleSide {
            let visible = singleSide ?? inputSide
            schedule(from: resume ? visible : old ?? visible)
        }
    }

    func stop() {
        syncTask?.cancel()
        syncTask = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for pane in panes {
            pane.isolation.onStateChange = nil
            pane.isolation.onNavigationDidFail = nil
            pane.isolation.invalidate()
        }
    }

    private func receive(_ event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor, window != nil, event.window === window else { return }
        for side in ReportSide.allCases {
            let view = panes[side.rawValue].webView
            guard !view.isHidden else { continue }
            if event.type == .keyDown {
                guard let responder = window?.firstResponder as? NSView, responder.isDescendant(of: view) else { continue }
            } else if !view.bounds.contains(view.convert(event.locationInWindow, from: nil)) { continue }
            inputSide = side
            if preferences.linked { schedule(from: side) }
            return
        }
    }

    private func schedule(from side: ReportSide) {
        inputSide = side
        lastInput = .now
        guard syncTask == nil else { return }
        syncTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(42)) } catch { return }
                await synchronize(from: inputSide)
                if lastInput.duration(to: .now) > .milliseconds(350) { break }
            }
            if !Task.isCancelled { self?.syncTask = nil }
        }
    }

    func synchronize(from side: ReportSide) async {
        guard preferences.linked else { return }
        let source = panes[side.rawValue].webView
        let destination = panes[1 - side.rawValue].webView
        let value = try? await source.callAsyncJavaScript("""
        const root = document.scrollingElement;
        return root ? root.scrollTop / Math.max(1, root.scrollHeight - root.clientHeight) : 0;
        """, arguments: [:], in: nil, contentWorld: world)
        guard !Task.isCancelled, preferences.linked, let fraction = value as? Double, fraction.isFinite else { return }
        _ = try? await destination.callAsyncJavaScript("""
        const root = document.scrollingElement;
        if (root) root.scrollTop = fraction * Math.max(0, root.scrollHeight - root.clientHeight);
        """, arguments: ["fraction": min(1, max(0, fraction))], in: nil, contentWorld: world)
    }
}
