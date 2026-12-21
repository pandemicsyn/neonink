import AppKit
import NeonInkCore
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
        webView.setAccessibilityLabel("Isolated HTML preview · \(revision)")
        webView.allowsBackForwardNavigationGestures = false
        isolation.attach(webView: webView)
    }

    func start() {
        isolation.load(documentURL: documentURL, libraryRootURL: Self.root, contentRevision: revision)
    }
}

enum ReportSide: Int, CaseIterable { case prior, current }

struct ReportComparisonView: View {
    let priorText: String
    let currentText: String
    let priorLabel: String
    let currentLabel: String
    let sourceCount: Int
    let showSource: () -> Void
    @AppStorage(HTMLPreviewPreferences.javaScriptEnabledKey) private var scripts = HTMLPreviewPreferences.defaultJavaScriptEnabled
    @State private var linked = true
    @State private var side = ReportSide.current
    @State private var failed = false

    var body: some View {
        GeometryReader { geometry in
            let narrow = geometry.size.width < 840
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Toggle("Link scrolling", isOn: $linked)
                        .help("Keep both revisions at the same reading position")
                    Label(scripts ? "Scripts on" : "Scripts off", systemImage: "lock.shield")
                        .help("Isolated HTML · Network blocked for both revisions")
                    Spacer()
                    Button(Self.sourceLabel(count: sourceCount), action: showSource)
                }.controlSize(.small).font(.callout).padding(.horizontal, 16).padding(.vertical, 8)
                if narrow {
                    Picker("Revision", selection: $side) {
                        Text(priorLabel).tag(ReportSide.prior)
                        Text(currentLabel).tag(ReportSide.current)
                    }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, 12).padding(.bottom, 8)
                } else {
                    HStack(spacing: 0) {
                        Text(priorLabel).frame(maxWidth: .infinity)
                        Text(currentLabel).frame(maxWidth: .infinity)
                    }.font(.callout.weight(.medium)).padding(.bottom, 8)
                }
                Divider()
                if failed {
                    ContentUnavailableView {
                        Label("HTML preview unavailable", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("The isolated preview could not load. You can still compare the saved source.")
                    } actions: {
                        Button("Show Source", action: showSource)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ReportPairSurface(priorText: priorText, currentText: currentText, priorLabel: priorLabel, currentLabel: currentLabel,
                                      policy: HTMLPreviewJavaScriptPolicy(isEnabled: scripts), linked: linked,
                                      singleSide: narrow ? side : nil, onFailure: { failed = true })
                        .id(scripts)
                        .overlay { if !narrow { Rectangle().fill(.separator).frame(width: 1) } }
                }
            }
        }.onChange(of: scripts) { failed = false }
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
    let linked: Bool
    let singleSide: ReportSide?
    let onFailure: () -> Void

    func makeNSView(context: Context) -> ReportPairHost {
        let host = ReportPairHost(prior: ReportRevisionPreview(source: priorText, revision: priorLabel, policy: policy),
                                  current: ReportRevisionPreview(source: currentText, revision: currentLabel, policy: policy))
        host.start(onFailure: onFailure)
        return host
    }

    func updateNSView(_ host: ReportPairHost, context: Context) {
        host.update(linked: linked, singleSide: singleSide)
    }

    static func dismantleNSView(_ host: ReportPairHost, coordinator: Void) {
        host.stop()
    }
}

/// Scroll linkage only transfers a clamped fraction after a local input event.
/// No page message handlers, document text, script callbacks or idle polling.
@MainActor
final class ReportPairHost: NSView {
    private let panes: [ReportRevisionPreview]
    private var singleSide: ReportSide?
    private var linked = true
    private var monitor: Any?
    private var syncTask: Task<Void, Never>?
    private var lastInput = ContinuousClock.now
    private var inputSide = ReportSide.current
    private let world = WKContentWorld.world(name: "app.neonink.comparisonScroll")

    init(prior: ReportRevisionPreview, current: ReportRevisionPreview) {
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

    func update(linked: Bool, singleSide: ReportSide?) {
        if self.linked && !linked { syncTask?.cancel(); syncTask = nil }
        let resume = !self.linked && linked
        let old = self.singleSide
        self.linked = linked
        self.singleSide = singleSide
        needsLayout = true
        if linked, resume || old != singleSide { schedule(from: old ?? inputSide) }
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
        guard window != nil, event.window === window else { return }
        for side in ReportSide.allCases {
            let view = panes[side.rawValue].webView
            guard !view.isHidden else { continue }
            if event.type == .keyDown {
                guard let responder = window?.firstResponder as? NSView, responder.isDescendant(of: view) else { continue }
            } else if !view.bounds.contains(view.convert(event.locationInWindow, from: nil)) { continue }
            inputSide = side
            if linked { schedule(from: side) }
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
        guard linked else { return }
        let source = panes[side.rawValue].webView
        let destination = panes[1 - side.rawValue].webView
        let value = try? await source.callAsyncJavaScript("""
        const root = document.scrollingElement;
        return root ? root.scrollTop / Math.max(1, root.scrollHeight - root.clientHeight) : 0;
        """, arguments: [:], in: nil, contentWorld: world)
        guard !Task.isCancelled, linked, let fraction = value as? Double, fraction.isFinite else { return }
        _ = try? await destination.callAsyncJavaScript("""
        const root = document.scrollingElement;
        if (root) root.scrollTop = fraction * Math.max(0, root.scrollHeight - root.clientHeight);
        """, arguments: ["fraction": min(1, max(0, fraction))], in: nil, contentWorld: world)
    }
}
