import AppKit
import CoreGraphics
import Foundation
import NeonInkCore
import WebKit

private final class MermaidBundleAnchor {}

/// Locations of the pinned `MarkdownKit` bundled Mermaid assets (`mermaid-bootstrap.html` and `mermaid.min.js`).
public struct MermaidBundledResources: Equatable, Sendable {
    public let bootstrapURL: URL
    public let scriptURL: URL
    public var resourceDirectoryURL: URL { bootstrapURL.deletingLastPathComponent().standardizedFileURL }

    public init(bootstrapURL: URL, scriptURL: URL) {
        self.bootstrapURL = bootstrapURL.standardizedFileURL
        self.scriptURL = scriptURL.standardizedFileURL
    }

    public static func locate(bundleSearchURLs: [URL] = []) -> MermaidBundledResources? {
        let name = "MarkdownKit_MarkdownKit"
        let anchor = Bundle(for: MermaidBundleAnchor.self)
        var dirs: [URL?] = bundleSearchURLs + [
            Bundle.main.resourceURL, anchor.resourceURL, anchor.bundleURL.deletingLastPathComponent(),
            Bundle.main.bundleURL, Bundle.main.bundleURL.deletingLastPathComponent()
        ] + Bundle.allBundles.flatMap { [$0.resourceURL, $0.bundleURL.deletingLastPathComponent()] }
        #if DEBUG
            if let env = ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_PATH"]
                ?? ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_URL"],
               let url = env.hasPrefix("file://") ? URL(string: env) : URL(fileURLWithPath: env) {
                dirs.insert(url, at: bundleSearchURLs.count)
            }
        #endif
        var seen = Set<String>()
        var bundles = dirs.compactMap { $0?.standardizedFileURL }.compactMap { dir -> Bundle? in
            let url = dir.pathExtension == "bundle" ? dir : dir.appendingPathComponent("\(name).bundle", isDirectory: true)
            return seen.insert(url.path).inserted ? Bundle(url: url) : nil
        }
        bundles += Bundle.allBundles.filter {
            $0.bundleURL.deletingPathExtension().lastPathComponent == name && seen.insert($0.bundleURL.standardizedFileURL.path).inserted
        }
        for bundle in bundles {
            guard let html = bundle.url(forResource: "mermaid-bootstrap", withExtension: "html")?.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL,
                  let js = bundle.url(forResource: "mermaid.min", withExtension: "js")?.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL,
                  html.deletingLastPathComponent() == js.deletingLastPathComponent(),
                  FileManager.default.isReadableFile(atPath: html.path),
                  FileManager.default.isReadableFile(atPath: js.path) else { continue }
            return MermaidBundledResources(bootstrapURL: html, scriptURL: js)
        }
        return nil
    }
}

/// Dedicated, reusable, network-isolated `WKWebView` renderer backed by MarkdownKit's pinned bundled `mermaid.min.js`.
@MainActor
public final class MermaidWebViewSnapshotRenderer: NSObject, MermaidSnapshotRendering, WKNavigationDelegate {
    public nonisolated static let defaultRendererVersion = "mermaid-10.9.5-neonink-v1"
    public static let blockRemoteRuleListIdentifier = "app.neonink.mermaid-renderer.bundle-only-v1"
    public nonisolated let rendererVersion = MermaidWebViewSnapshotRenderer.defaultRendererVersion
    nonisolated static let diagramPadding: CGFloat = 12

    /// Deny-by-default rule list blocking all remote and arbitrary local loads while allowing only
    /// the trusted bundled Mermaid bootstrap/script (further confined by `loadFileURL` read-only root),
    /// inline `data:image/` assets used by built-in Mermaid diagram icons, and `about:blank`.
    private static let contentRuleListJSON = #"""
    [
      {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^file:///.*/mermaid-bootstrap\\.html$"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^file:///.*/mermaid\\.min\\.js$"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^data:image/"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}}
    ]
    """#

    struct SnapshotLayoutLimits: Equatable, Sendable { let maxContentWidth, maxContentHeight, padding: CGFloat }
    struct SnapshotPlan: Equatable, Sendable { let contentSize: CGSize; let snapshotWidthPoints: CGFloat; let expectedPixelSize: CGSize }

    private enum StepFailure: Error, Sendable {
        case cancelled
        case invalidated
        case timedOut
        case failed(MermaidFailureReason)

        var reason: MermaidFailureReason {
            switch self {
            case .cancelled: .renderFailed("Cancelled")
            case .invalidated: .renderFailed("Renderer invalidated")
            case .timedOut: .timedOut
            case .failed(let reason): reason
            }
        }
    }

    @MainActor
    private final class RenderState {
        var hasOutstandingDOMMutation = false
    }

    @MainActor
    private final class Step<Value: Sendable> {
        private var continuation: CheckedContinuation<Result<Value, StepFailure>, Never>?
        private var onDone: (@MainActor () -> Void)?
        var timeoutTask: Task<Void, Never>?
        var workTask: Task<Void, Never>?

        init(_ cont: CheckedContinuation<Result<Value, StepFailure>, Never>, onDone: @escaping @MainActor () -> Void) {
            self.continuation = cont
            self.onDone = onDone
        }

        func finish(_ result: Result<Value, StepFailure>) {
            guard let continuation else { return }
            self.continuation = nil
            timeoutTask?.cancel(); timeoutTask = nil
            workTask?.cancel(); workTask = nil
            let cleanup = onDone; onDone = nil
            cleanup?()
            continuation.resume(returning: result)
        }
    }

    private enum RenderOutcome: Sendable { case snapshot(MermaidSnapshot), syntaxError(MermaidFailureReason) }

    private let configuration: MermaidSnapshotConfiguration
    private let ruleCompiler: ContentRuleCompiler
    private var resources: MermaidBundledResources?
    private var webView: WKWebView?
    // These rules cover only the fixed Mermaid bundle. Each replacement view
    // installs them before it can navigate, even after a cancelled bootstrap.
    private var compiledContentRuleList: WKContentRuleList?
    private var hasInstalledRules = false
    private var isReady = false
    private var isInvalidated = false
    private var isBusy = false
    private var slotWaiters: [(id: UUID, cont: CheckedContinuation<Bool, Never>)] = []
    private var stepSeq: UInt64 = 0
    private var diagramSeq: UInt64 = 0
    private var activeStep: (id: UInt64, viewID: ObjectIdentifier, fail: @MainActor (StepFailure) -> Void)?
    private var pendingBootstrap: (stepID: UInt64, viewID: ObjectIdentifier, nav: WKNavigation?, finish: @MainActor (Result<Void, StepFailure>) -> Void)?

    public nonisolated static func isAllowedNavigation(url: URL, bootstrapURL: URL) -> Bool {
        if url.absoluteString.lowercased() == "about:blank" { return true }
        guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil else { return false }
        let canon: (URL) -> String = { URL(fileURLWithPath: $0.path).standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path }
        return canon(url) == canon(bootstrapURL)
    }

    nonisolated static func layoutLimits(targetWidth: CGFloat, scale: CGFloat, maxPixelDimension: Int = MermaidSnapshotConfiguration.maxPixelDimension) -> SnapshotLayoutLimits {
        let maxPixels = CGFloat(max(1, maxPixelDimension))
        let maxLogical = max(1.0, (maxPixels / ((scale.isFinite && scale > 0) ? scale : 1.0)).rounded(.down))
        let maxW = max(1.0, min((targetWidth.isFinite && targetWidth > 0) ? targetWidth.rounded(.down) : maxLogical, maxLogical))
        let maxPad = max(0.0, ((min(maxW, maxLogical) - 1.0) / 2.0).rounded(.down))
        return SnapshotLayoutLimits(maxContentWidth: maxW, maxContentHeight: maxLogical, padding: min(diagramPadding, maxPad))
    }

    nonisolated static func snapshotPlan(measuredSize: CGSize, scale: CGFloat, backingScale: CGFloat, maxPixelDimension: Int = MermaidSnapshotConfiguration.maxPixelDimension) -> SnapshotPlan? {
        guard measuredSize.width.isFinite, measuredSize.height.isFinite, measuredSize.width > 0, measuredSize.height > 0, scale.isFinite, scale > 0 else { return nil }
        let content = CGSize(width: max(1.0, measuredSize.width.rounded(.up)), height: max(1.0, measuredSize.height.rounded(.up)))
        let maxPixels = CGFloat(max(1, maxPixelDimension))
        let targetW = content.width * scale, targetH = content.height * scale
        let fit = min(1.0, min(maxPixels / targetW, maxPixels / targetH))
        let pixelW = max(1.0, (targetW * fit).rounded(.down)), pixelH = max(1.0, (targetH * fit).rounded(.down))
        let safeBacking = (backingScale.isFinite && backingScale > 0) ? backingScale : 1.0
        return SnapshotPlan(contentSize: content, snapshotWidthPoints: max(1.0, pixelW / safeBacking), expectedPixelSize: CGSize(width: pixelW, height: pixelH))
    }

    nonisolated static func pixelBoundedImage(_ cgImage: CGImage, maxPixelDimension: Int) -> CGImage? {
        let limit = max(1, maxPixelDimension)
        if cgImage.width <= limit, cgImage.height <= limit { return cgImage }
        let fit = min(CGFloat(limit) / CGFloat(cgImage.width), CGFloat(limit) / CGFloat(cgImage.height))
        let targetW = max(1, Int((CGFloat(cgImage.width) * fit).rounded(.down))), targetH = max(1, Int((CGFloat(cgImage.height) * fit).rounded(.down)))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: targetW, height: targetH, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }

    public init(configuration: MermaidSnapshotConfiguration = .default, resources: MermaidBundledResources? = nil, ruleCompiler: ContentRuleCompiler? = nil) {
        self.configuration = configuration
        self.resources = resources
        self.ruleCompiler = ruleCompiler ?? HTMLIsolation.makeContentRuleCompiler()
        super.init()
    }

    public func render(source: String, theme: MermaidThemeStyle, targetWidth: CGFloat, scale: CGFloat) async -> Result<MermaidSnapshot, MermaidFailureReason> {
        let sourceBytes = source.utf8.count
        if sourceBytes > configuration.maxSourceBytes { return .failure(.sourceTooLarge(actualBytes: sourceBytes, maxBytes: configuration.maxSourceBytes)) }
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.emptySource) }
        guard (1...CGFloat(MermaidSnapshotConfiguration.maxPixelDimension)).contains(targetWidth), (1...3).contains(scale) else { return .failure(.invalidDimensions) }
        guard await acquireSlot() else { return .failure(.renderFailed(isInvalidated ? "Renderer invalidated" : "Cancelled")) }
        defer { releaseSlot() }
        guard !isInvalidated, !Task.isCancelled else { return .failure(.renderFailed(isInvalidated ? "Renderer invalidated" : "Cancelled")) }

        let deadline = ContinuousClock.now.advanced(by: configuration.renderTimeout)
        let readyView: WKWebView
        switch await ensureReady(until: deadline) {
        case .success(let view): readyView = view
        case .failure(let reason): return .failure(reason)
        }
        guard !isInvalidated, !Task.isCancelled, webView === readyView else { return .failure(.renderFailed(isInvalidated ? "Renderer invalidated" : "Cancelled")) }
        return await runRender(in: readyView, source: source, theme: theme, targetWidth: targetWidth, scale: scale, until: deadline)
    }

    public func invalidate() async {
        isInvalidated = true
        let activeFail = activeStep?.fail
        activeStep = nil
        retireWebView()
        compiledContentRuleList = nil
        activeFail?(.invalidated)
        let waiters = slotWaiters
        slotWaiters.removeAll()
        waiters.forEach { $0.cont.resume(returning: false) }
    }

    private func acquireSlot() async -> Bool {
        guard !isInvalidated, !Task.isCancelled else { return false }
        if !isBusy { isBusy = true; return true }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if isInvalidated || Task.isCancelled { cont.resume(returning: false); return }
                if !isBusy { isBusy = true; cont.resume(returning: true); return }
                slotWaiters.append((waiterID, cont))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let idx = self.slotWaiters.firstIndex(where: { $0.id == waiterID }) else { return }
                self.slotWaiters.remove(at: idx).cont.resume(returning: false)
            }
        }
    }

    private func releaseSlot() {
        if slotWaiters.isEmpty { isBusy = false } else { slotWaiters.removeFirst().cont.resume(returning: true) }
    }

    private func makeWebView() -> WKWebView {
        let cfg = HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: .enabled)
        // This renderer stays offscreen for its entire lifetime. Its isolated bundle
        // must be schedulable while producing a requested snapshot.
        cfg.preferences.inactiveSchedulingPolicy = .none
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 720, height: 720), configuration: cfg)
        view.navigationDelegate = self
        view.underPageBackgroundColor = .clear
        return view
    }

    private func retireWebView() {
        isReady = false
        hasInstalledRules = false
        pendingBootstrap = nil
        guard let old = webView else { return }
        old.stopLoading()
        old.navigationDelegate = nil
        old.configuration.userContentController.removeAllContentRuleLists()
        old.configuration.userContentController.removeAllUserScripts()
        webView = nil
    }

    private func immediateStepFailure(until deadline: ContinuousClock.Instant) -> StepFailure? {
        if isInvalidated { return .invalidated }
        if Task.isCancelled { return .cancelled }
        return deadline > ContinuousClock.now ? nil : .timedOut
    }

    private func ensureReady(until deadline: ContinuousClock.Instant) async -> Result<WKWebView, MermaidFailureReason> {
        if isReady, hasInstalledRules, compiledContentRuleList != nil, let existing = webView { return .success(existing) }
        if resources == nil { resources = MermaidBundledResources.locate() }
        guard let resources else { return .failure(.resourcesUnavailable) }
        if let failure = immediateStepFailure(until: deadline) { return .failure(failure.reason) }
        let view = webView ?? { let v = makeWebView(); webView = v; return v }()

        if !hasInstalledRules {
            if let list = compiledContentRuleList {
                view.configuration.userContentController.add(list)
                hasInstalledRules = true
            } else {
                let rulesResult: Result<Void, StepFailure> = await runStep(until: deadline, webView: view) { stepID, finish in
                    ruleCompiler(Self.blockRemoteRuleListIdentifier, Self.contentRuleListJSON) { [weak self, weak view] compiled in
                        guard let self, !self.isInvalidated, let view, self.webView === view, self.activeStep?.id == stepID else { return }
                        switch compiled {
                        case .compiled(let list):
                            self.compiledContentRuleList = list
                            view.configuration.userContentController.add(list)
                            self.hasInstalledRules = true
                            finish(.success(()))
                        case .missingStore: finish(.failure(.failed(.isolationUnavailable("Content rule store unavailable."))))
                        case .failed(let detail): finish(.failure(.failed(.isolationUnavailable(detail))))
                        case .emptyRuleList: finish(.failure(.failed(.isolationUnavailable("Empty remote-blocking rule list."))))
                        }
                    }
                    return nil
                }
                if case .failure(let failure) = rulesResult { retireWebView(); return .failure(failure.reason) }
            }
        }

        let navResult: Result<Void, StepFailure> = await runStep(until: deadline, webView: view) { stepID, finish in
            pendingBootstrap = (stepID, ObjectIdentifier(view), nil, finish)
            if let nav = view.loadFileURL(resources.bootstrapURL, allowingReadAccessTo: resources.resourceDirectoryURL) {
                if pendingBootstrap?.stepID == stepID { pendingBootstrap?.nav = nav }
            } else {
                finish(.failure(.failed(.resourcesUnavailable)))
            }
            return nil
        }
        if case .failure(let failure) = navResult { retireWebView(); return .failure(failure.reason) }

        let probeResult: Result<Void, StepFailure> = await runStep(until: deadline, webView: view) { stepID, finish in
            Task { @MainActor [weak self, weak view] in
                guard let self, let view, self.webView === view, self.activeStep?.id == stepID else { return }
                let raw = try? await view.callAsyncJavaScript("return typeof window.mermaid?.render === 'function';", arguments: [:], in: nil, contentWorld: .page)
                guard self.webView === view, self.activeStep?.id == stepID else { return }
                finish((raw as? Bool) == true ? .success(()) : .failure(.failed(.resourcesUnavailable)))
            }
        }
        guard case .success = probeResult, webView === view, !isInvalidated, hasInstalledRules, compiledContentRuleList != nil else {
            retireWebView()
            if case .failure(let failure) = probeResult { return .failure(failure.reason) }
            return .failure(.renderFailed(isInvalidated ? "Renderer invalidated" : "Cancelled"))
        }
        isReady = true
        return .success(view)
    }

    @concurrent
    private static func prepareSnapshot(_ raw: CGImage, size: CGSize, scale: CGFloat) async -> MermaidSnapshot? {
        guard !Task.isCancelled,
              let image = pixelBoundedImage(raw, maxPixelDimension: MermaidSnapshotConfiguration.maxPixelDimension) else { return nil }
        return MermaidSnapshot(cgImage: image, intrinsicSize: size, scale: scale)
    }

    private func runRender(
        in webView: WKWebView,
        source: String,
        theme: MermaidThemeStyle,
        targetWidth: CGFloat,
        scale: CGFloat,
        until deadline: ContinuousClock.Instant
    ) async -> Result<MermaidSnapshot, MermaidFailureReason> {
        let limits = Self.layoutLimits(targetWidth: targetWidth, scale: scale)
        let bg = theme.colors.readerBackground
        webView.underPageBackgroundColor = NSColor(srgbRed: CGFloat(bg.red), green: CGFloat(bg.green), blue: CGFloat(bg.blue), alpha: 1.0)
        webView.frame = CGRect(x: 0, y: 0, width: limits.maxContentWidth, height: min(1024, limits.maxContentHeight))
        diagramSeq &+= 1

        let themeVars = theme.themeVariables()
        let bgHex = themeVars["background"] ?? bg.hex
        let cfgObj: [String: Any] = [
            "startOnLoad": false, "securityLevel": "strict",
            "secure": ["secure", "securityLevel", "startOnLoad", "maxTextSize", "maxEdges"],
            "theme": "base", "darkMode": theme.appearance == .dark,
            "maxTextSize": max(50_000, source.utf16.count + 1_024),
            "themeVariables": themeVars, "flowchart": ["useMaxWidth": true, "htmlLabels": true]
        ]
        guard let cfgJSON = (try? JSONSerialization.data(withJSONObject: cfgObj)).flatMap({ String(data: $0, encoding: .utf8) }) else {
            return .failure(.renderFailed("Failed to encode Mermaid config."))
        }

        let diagramID = "neonink-mermaid-\(diagramSeq)"
        let state = RenderState()
        let outcome: Result<RenderOutcome, StepFailure> = await runStep(until: deadline, webView: webView) { stepID, finish in
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, self.webView === webView, self.activeStep?.id == stepID else { return }
                do {
                    state.hasOutstandingDOMMutation = true
                    let raw = try await webView.callAsyncJavaScript(
                        Self.renderScript,
                        arguments: [
                            "source": source, "diagramId": diagramID,
                            "maxContentWidth": Double(limits.maxContentWidth), "maxContentHeight": Double(limits.maxContentHeight),
                            "padding": Double(limits.padding), "backgroundColor": bgHex, "configJSON": cfgJSON
                        ],
                        in: nil, contentWorld: .page
                    )
                    guard self.webView === webView, self.activeStep?.id == stepID else { return }
                    state.hasOutstandingDOMMutation = false
                    guard let dict = raw as? [String: Any] else { finish(.failure(.failed(.renderFailed("Unexpected Mermaid renderer response.")))); return }
                    guard (dict["ok"] as? Bool) == true else {
                        finish(.success(.syntaxError(.renderFailed((dict["error"] as? String) ?? "Mermaid rendering failed."))))
                        return
                    }
                    let backing = max(1.0, webView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0)
                    guard let rw = (dict["width"] as? NSNumber)?.doubleValue, let rh = (dict["height"] as? NSNumber)?.doubleValue,
                          let plan = Self.snapshotPlan(measuredSize: CGSize(width: rw, height: rh), scale: scale, backingScale: backing) else {
                        finish(.failure(.failed(.renderFailed("Invalid Mermaid SVG bounds."))))
                        return
                    }
                    webView.frame = CGRect(origin: .zero, size: plan.contentSize)
                    webView.layoutSubtreeIfNeeded()
                    let snapCfg = WKSnapshotConfiguration()
                    snapCfg.rect = CGRect(origin: .zero, size: plan.contentSize)
                    snapCfg.snapshotWidth = NSNumber(value: Double(plan.snapshotWidthPoints))
                    snapCfg.afterScreenUpdates = true

                    let image = try await webView.takeSnapshot(configuration: snapCfg)
                    guard self.webView === webView, self.activeStep?.id == stepID else { return }
                    guard let rawCG = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                        finish(.failure(.failed(.renderFailed("Invalid snapshot image."))))
                        return
                    }
                    let snapshot = await Self.prepareSnapshot(rawCG, size: plan.contentSize, scale: scale)
                    guard self.webView === webView, self.activeStep?.id == stepID else { return }
                    guard let snap = snapshot else {
                        finish(.failure(.failed(.renderFailed("Could not prepare the diagram image."))))
                        return
                    }
                    finish(.success(.snapshot(snap)))
                } catch {
                    guard self.webView === webView, self.activeStep?.id == stepID else { return }
                    finish(.failure(.failed(.renderFailed(error.localizedDescription))))
                }
            }
        }

        switch outcome {
        case .success(.snapshot(let snapshot)): return .success(snapshot)
        case .success(.syntaxError(let reason)): return .failure(reason)
        case .failure(.cancelled) where !state.hasOutstandingDOMMutation && !isInvalidated && self.webView === webView:
            // Once JavaScript has returned, only a read-only snapshot can still
            // finish. The step ID rejects its result if a new diagram has started.
            return .failure(.renderFailed("Cancelled"))
        case .failure(let failure):
            retireWebView()
            return .failure(failure.reason)
        }
    }

    private func runStep<Value: Sendable>(
        until deadline: ContinuousClock.Instant,
        webView: WKWebView,
        start: (UInt64, @escaping @MainActor (Result<Value, StepFailure>) -> Void) -> Task<Void, Never>?
    ) async -> Result<Value, StepFailure> {
        if let failure = immediateStepFailure(until: deadline) { return .failure(failure) }
        stepSeq &+= 1
        let stepID = stepSeq, viewID = ObjectIdentifier(webView)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if let failure = immediateStepFailure(until: deadline) { cont.resume(returning: .failure(failure)); return }
                let step = Step<Value>(cont) { [weak self] in
                    if self?.activeStep?.id == stepID { self?.activeStep = nil }
                    if self?.pendingBootstrap?.stepID == stepID { self?.pendingBootstrap = nil }
                }
                activeStep = (stepID, viewID, { step.finish(.failure($0)) })
                step.timeoutTask = Task { @MainActor [weak self, weak step] in
                    try? await ContinuousClock().sleep(until: deadline)
                    guard !Task.isCancelled, let self, let step, self.activeStep?.id == stepID else { return }
                    step.finish(.failure(.timedOut))
                }
                let work = start(stepID) { step.finish($0) }
                if activeStep?.id == stepID { step.workTask = work } else { work?.cancel() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.activeStep?.id == stepID else { return }
                self.activeStep?.fail(.cancelled)
            }
        }
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @MainActor @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        guard self.webView === webView, !isInvalidated, hasInstalledRules, compiledContentRuleList != nil, !isReady,
              navigationAction.targetFrame?.isMainFrame == true,
              let res = resources, let url = navigationAction.request.url,
              Self.isAllowedNavigation(url: url, bootstrapURL: res.bootstrapURL) else {
            preferences.allowsContentJavaScript = false
            decisionHandler(.cancel, preferences)
            return
        }
        preferences.allowsContentJavaScript = url.isFileURL
        decisionHandler(.allow, preferences)
    }

    public func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @MainActor @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishBootstrap(in: webView, navigation: navigation, result: .success(()))
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishBootstrap(in: webView, navigation: navigation, result: .failure(.failed(.renderFailed(error.localizedDescription))))
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishBootstrap(in: webView, navigation: navigation, result: .failure(.failed(.renderFailed(error.localizedDescription))))
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard self.webView === webView else { return }
        let fail = activeStep?.viewID == ObjectIdentifier(webView) ? activeStep?.fail : nil
        retireWebView()
        fail?(.failed(.renderFailed("WebContent process terminated.")))
    }

    private func finishBootstrap(in webView: WKWebView, navigation: WKNavigation?, result: Result<Void, StepFailure>) {
        guard self.webView === webView, hasInstalledRules, compiledContentRuleList != nil, let pending = pendingBootstrap,
              pending.viewID == ObjectIdentifier(webView), pending.nav === navigation,
              activeStep?.id == pending.stepID else { return }
        pendingBootstrap = nil
        pending.finish(result)
    }

    private static let renderScript = """
    const root = document.getElementById('mermaid-root');
    if (!root) return { ok: false, error: 'Missing mermaid-root' };
    const clean = () => ['d' + diagramId, diagramId].forEach(id => { const el = document.getElementById(id); if (el && !root.contains(el)) el.remove(); });
    try {
        if (!window.mermaid?.render) return { ok: false, error: 'window.mermaid unavailable' };
        document.documentElement.style.cssText = `margin:0;padding:0;background:${backgroundColor};overflow:hidden;`;
        document.body.style.cssText = `margin:0;padding:0;background:${backgroundColor};overflow:hidden;`;
        root.innerHTML = '';
        root.removeAttribute('data-processed');
        root.style.cssText = `display:inline-block;box-sizing:border-box;padding:${padding}px;max-width:${maxContentWidth}px;width:auto;background:${backgroundColor};`;
        window.mermaid.mermaidAPI?.globalReset?.();
        window.mermaid.initialize(JSON.parse(configJSON));
        const res = await window.mermaid.render(diagramId, source, root);
        const cfg = window.mermaid.mermaidAPI?.getConfig?.();
        if (cfg && cfg.securityLevel !== 'strict') { root.innerHTML = ''; clean(); return { ok: false, error: 'Mermaid securityLevel violation' }; }
        if (!res?.svg) { root.innerHTML = ''; clean(); return { ok: false, error: 'Empty SVG' }; }
        root.innerHTML = res.svg;
        clean();
        const svg = root.querySelector('svg');
        if (!svg) { root.innerHTML = ''; return { ok: false, error: 'Missing SVG' }; }
        const innerMaxW = Math.max(1, maxContentWidth - padding * 2), innerMaxH = Math.max(1, maxContentHeight - padding * 2);
        const vb = svg.viewBox?.baseVal;
        let nw = (vb && vb.width > 0) ? vb.width : 0, nh = (vb && vb.height > 0) ? vb.height : 0;
        if (!(nw > 0 && nh > 0)) {
            const bb = typeof svg.getBBox === 'function' ? svg.getBBox() : null, r = svg.getBoundingClientRect();
            const bx = (bb && bb.width > 0 && bb.x < 0) ? bb.x : 0, by = (bb && bb.height > 0 && bb.y < 0) ? bb.y : 0;
            nw = (bb && bb.width > 0) ? (bb.x + bb.width - bx) : r.width;
            nh = (bb && bb.height > 0) ? (bb.y + bb.height - by) : r.height;
            if (nw > 0 && nh > 0) svg.setAttribute('viewBox', `${bx} ${by} ${nw} ${nh}`);
        }
        if (!(nw > 0 && nh > 0)) { root.innerHTML = ''; return { ok: false, error: 'Invalid SVG dimensions' }; }
        svg.setAttribute('preserveAspectRatio', 'xMidYMid meet');
        const applySize = (w, h) => {
            svg.setAttribute('width', String(w)); svg.setAttribute('height', String(h));
            svg.style.cssText = `display:block;max-width:none;max-height:none;width:${w}px;height:${h}px;`;
            void root.offsetWidth;
        };
        const fit = Math.min(1, innerMaxW / nw, innerMaxH / nh);
        const sw = Math.max(1, nw * fit), sh = Math.max(1, nh * fit);
        applySize(sw, sh);
        let out = root.getBoundingClientRect();
        if (Math.ceil(out.width) > maxContentWidth || Math.ceil(out.height) > maxContentHeight) {
            const corr = Math.min(innerMaxW / Math.max(1, out.width - padding * 2), innerMaxH / Math.max(1, out.height - padding * 2));
            if (corr > 0 && corr < 1) { applySize(Math.max(1, Math.floor(sw * corr)), Math.max(1, Math.floor(sh * corr))); out = root.getBoundingClientRect(); }
        }
        return { ok: true, width: Math.max(1, Math.ceil(out.width)), height: Math.max(1, Math.ceil(out.height)) };
    } catch (e) { root.innerHTML = ''; clean(); return { ok: false, error: String(e?.message ?? e) }; }
    """
}
