import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI
import WebKit

struct IsolatedHTMLPreviewView: View {
    let documentURL: URL
    let libraryRootURL: URL
    let library: LibraryRecord?
    let contentRevision: String?
    let themeSnapshot: ResolvedThemeSnapshot
    private var colors: ThemePaletteColors { themeSnapshot.colors }
    let passageSelectionController: PassageSelectionController?
    let onBlockedNavigation: (String) -> Void
    let onMissingAssets: ((String, String) -> Void)?
    let onViewSource: () -> Void
    let onStateChange: (IsolatedHTMLPreviewState) -> Void
    let onDocumentNavigationDidFinish: ((URL, String?) -> Void)?

    private struct PreviewScope: Hashable {
        let root: URL
        let identity: LibraryRootIdentity?
        let exclusions: [String]
        let javaScriptEnabled: Bool
        let retry: Int
    }

    @AppStorage(HTMLPreviewPreferences.javaScriptEnabledKey)
    private var javaScriptEnabled = HTMLPreviewPreferences.defaultJavaScriptEnabled
    @State private var previewState: IsolatedHTMLPreviewState = .preparing
    @State private var retryNonce: Int = 0

    init(
        documentURL: URL,
        libraryRootURL: URL,
        library: LibraryRecord? = nil,
        contentRevision: String? = nil,
        themeSnapshot: ResolvedThemeSnapshot,
        passageSelectionController: PassageSelectionController? = nil,
        onBlockedNavigation: @escaping (String) -> Void,
        onMissingAssets: ((String, String) -> Void)? = nil,
        onViewSource: @escaping () -> Void,
        onStateChange: @escaping (IsolatedHTMLPreviewState) -> Void,
        onDocumentNavigationDidFinish: ((URL, String?) -> Void)? = nil
    ) {
        self.documentURL = documentURL
        self.libraryRootURL = libraryRootURL
        self.library = library
        self.contentRevision = contentRevision
        self.themeSnapshot = themeSnapshot
        self.passageSelectionController = passageSelectionController
        self.onBlockedNavigation = onBlockedNavigation
        self.onMissingAssets = onMissingAssets
        self.onViewSource = onViewSource
        self.onStateChange = onStateChange
        self.onDocumentNavigationDidFinish = onDocumentNavigationDidFinish
    }

    private var isReady: Bool {
        if case .loaded = previewState {
            return true
        }
        return false
    }

    var body: some View {
        ZStack {
            IsolatedHTMLWebViewRepresentable(
                documentURL: documentURL,
                libraryRootURL: libraryRootURL,
                library: library,
                contentRevision: contentRevision,
                themeSnapshot: themeSnapshot,
                retryNonce: retryNonce,
                policy: HTMLPreviewJavaScriptPolicy(isEnabled: javaScriptEnabled),
                passageSelectionController: passageSelectionController,
                onBlockedNavigation: onBlockedNavigation,
                onMissingAssets: onMissingAssets,
                onStateChange: { newState in
                    previewState = newState
                    onStateChange(newState)
                },
                onDocumentNavigationDidFinish: { url, revision in
                    onDocumentNavigationDidFinish?(url, revision)
                }
            )
            // A new identity retires both the page and its data store. Revisions of
            // the same report can still use the existing view and compiled rules.
            .id(PreviewScope(root: libraryRootURL, identity: library?.rootIdentity, exclusions: library?.exclusions ?? [], javaScriptEnabled: javaScriptEnabled, retry: retryNonce))
            .opacity(isReady ? 1 : 0)
            .allowsHitTesting(isReady)
            .accessibilityHidden(!isReady)

            if case .failed(let failure) = previewState {
                failedFallbackView(failure: failure)
            }
        }
        .background(colors.readerBackground.swiftUIColor)
    }

    private func failedFallbackView(failure: IsolatedHTMLPreviewFailure) -> some View {
        VStack(spacing: 18) {
            Spacer()

            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 36, weight: .regular))
                    .foregroundStyle(colors.readerBackground.warningText.swiftUIColor)
                    .accessibilityHidden(true)

                Text(failure.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)

                Text(failure.message)
                    .font(.system(size: 13))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 440)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    viewSourceButton
                    retryPreviewButton
                    revealInFinderButton
                    openInDefaultAppButton
                }

                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        viewSourceButton
                        retryPreviewButton
                    }
                    HStack(spacing: 8) {
                        revealInFinderButton
                        openInDefaultAppButton
                    }
                }

                VStack(spacing: 8) {
                    viewSourceButton
                    retryPreviewButton
                    revealInFinderButton
                    openInDefaultAppButton
                }
            }

            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(colors.readerBackground.swiftUIColor)
    }

    private var viewSourceButton: some View {
        Button {
            onViewSource()
        } label: {
            Label("View Source", systemImage: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.accent.contrastingText.swiftUIColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colors.accent.swiftUIColor)
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("View Source")
        .accessibilityHint("Inspect the HTML file safely in source view")
    }

    private var retryPreviewButton: some View {
        Button {
            retryNonce &+= 1
        } label: {
            Label("Retry", systemImage: "arrow.clockwise")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colors.windowBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Retry Isolated Preview")
        .accessibilityHint("Attempt to compile WebKit remote-blocking rules again")
    }

    private var revealInFinderButton: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([documentURL])
        } label: {
            Label("Show in Finder", systemImage: "finder")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colors.windowBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Show in Finder")
        .accessibilityHint("Show this HTML file in Finder without modifying it")
    }

    private var openInDefaultAppButton: some View {
        Button {
            NSWorkspace.shared.open(documentURL)
        } label: {
            Label("Open in Default App", systemImage: "arrow.up.forward.app")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colors.windowBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Open in Default App")
        .accessibilityHint("Open this HTML file in its default macOS application")
    }
}

private struct IsolatedHTMLWebViewRepresentable: NSViewRepresentable {
    let documentURL: URL
    let libraryRootURL: URL
    let library: LibraryRecord?
    let contentRevision: String?
    let themeSnapshot: ResolvedThemeSnapshot
    private var colors: ThemePaletteColors { themeSnapshot.colors }
    let retryNonce: Int
    let policy: HTMLPreviewJavaScriptPolicy
    let passageSelectionController: PassageSelectionController?
    let onBlockedNavigation: (String) -> Void
    let onMissingAssets: ((String, String) -> Void)?
    let onStateChange: (IsolatedHTMLPreviewState) -> Void
    let onDocumentNavigationDidFinish: (URL, String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSView {
        // Own the sibling container for the native highlight overlay.
        let container = NSView()
        let appearance = NSAppearance(named: themeSnapshot.isDarkSurface ? .darkAqua : .aqua)
        container.appearance = appearance
        let config = HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: policy)
        let webView = IsolatedHTMLWebView(frame: container.bounds, configuration: config)
        webView.appendSelectionActions = { [weak coordinator = context.coordinator] menu in
            coordinator?.parent.passageSelectionController?.appendSelectionActions(to: menu)
        }
        webView.autoresizingMask = [.width, .height]
        webView.appearance = appearance
        Self.applyAccessibility(to: webView, documentURL: documentURL, policy: policy)
        container.addSubview(webView)
        context.coordinator.attach(webView: webView)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        context.coordinator.parent = self
        let appearance = NSAppearance(named: themeSnapshot.isDarkSurface ? .darkAqua : .aqua)
        if container.appearance?.name != appearance?.name {
            container.appearance = appearance
        }
        context.coordinator.applyAppearanceAndAccessibility(
            appearance: appearance,
            documentURL: documentURL,
            policy: policy
        )
        context.coordinator.syncPassageSelectionController(passageSelectionController, colors: colors)
        context.coordinator.sync(documentURL: documentURL, libraryRootURL: libraryRootURL, contentRevision: contentRevision)
    }

    fileprivate static func applyAccessibility(
        to webView: WKWebView,
        documentURL: URL,
        policy: HTMLPreviewJavaScriptPolicy
    ) {
        let name = documentURL.lastPathComponent
        let label = name.isEmpty
            ? "Isolated HTML preview"
            : "Isolated HTML preview: \(name)"
        if webView.accessibilityLabel() != label {
            webView.setAccessibilityLabel(label)
        }
        let value = policy.allowsContentJavaScript ? "JavaScript On" : "JavaScript Off"
        if (webView.accessibilityValue() as? String) != value {
            webView.setAccessibilityValue(value)
        }
        webView.setAccessibilityHelp(
            "Read-only isolated HTML file. Select text to annotate in Review."
        )
    }

    static func dismantleNSView(_ container: NSView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    @MainActor
    final class Coordinator {
        var parent: IsolatedHTMLWebViewRepresentable
        let controller: IsolatedHTMLPreviewController
        private weak var webView: WKWebView?
        private var passageBridge: PassageHTMLWebViewBridge?
        private var lastFinishedDocument: (url: URL, revision: String?)?

        init(_ parent: IsolatedHTMLWebViewRepresentable) {
            self.parent = parent
            self.controller = IsolatedHTMLPreviewController(javaScriptPolicy: parent.policy, library: parent.library)

            self.controller.onBlockedNavigation = { [weak self] message in
                self?.parent.onBlockedNavigation(message)
            }
            self.controller.onMissingAssets = { [weak self] message, detail in
                guard let self else { return }
                if let present = self.parent.onMissingAssets { present(message, detail) }
                else { self.parent.onBlockedNavigation(message) }
            }
            self.controller.onStateChange = { [weak self] newState in
                guard let self else { return }
                let expectedDocURL = self.controller.activeDocumentURL
                let expectedRootURL = self.controller.activeLibraryRootURL
                let expectedRevision = self.controller.activeContentRevision
                switch newState {
                case .failed(let failure):
                    self.lastFinishedDocument = nil
                    self.passageBridge?.handlePreviewFailure(reason: failure.message)
                case .idle, .preparing:
                    self.lastFinishedDocument = nil
                case .loaded:
                    // The controller has submitted a navigation. Wait for WebKit
                    // to finish the matching page before exposing it to the reader.
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard self.controller.state == newState,
                          self.controller.activeDocumentURL == expectedDocURL,
                          self.controller.activeLibraryRootURL == expectedRootURL,
                          self.controller.activeContentRevision == expectedRevision else {
                        return
                    }
                    self.parent.onStateChange(newState)
                }
            }
            self.controller.onDocumentNavigationDidFinish = { [weak self] finishedURL, finishedRevision in
                guard let self else { return }
                self.lastFinishedDocument = (finishedURL, finishedRevision)
                self.passageBridge?.handleDocumentNavigationDidFinish(
                    documentURL: finishedURL,
                    contentRevision: finishedRevision
                )
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard self.controller.activeDocumentURL == finishedURL,
                          self.controller.activeContentRevision == finishedRevision else {
                        return
                    }
                    guard case .loaded = self.controller.state else { return }
                    self.parent.onStateChange(.loaded(finishedURL))
                    self.parent.onDocumentNavigationDidFinish(finishedURL, finishedRevision)
                }
            }
        }

        func attach(webView: WKWebView) {
            self.webView = webView
            controller.attach(webView: webView)
        }

        func applyAppearanceAndAccessibility(
            appearance: NSAppearance?,
            documentURL: URL,
            policy: HTMLPreviewJavaScriptPolicy
        ) {
            guard let webView else { return }
            if webView.appearance?.name != appearance?.name {
                webView.appearance = appearance
            }
            IsolatedHTMLWebViewRepresentable.applyAccessibility(
                to: webView,
                documentURL: documentURL,
                policy: policy
            )
        }

        func syncPassageSelectionController(
            _ selectionController: PassageSelectionController?,
            colors: ThemePaletteColors
        ) {
            if let selectionController {
                if passageBridge == nil {
                    let bridge = PassageHTMLWebViewBridge(themeColors: colors)
                    passageBridge = bridge
                    if let webView {
                        bridge.attach(
                            webView: webView,
                            selectionController: selectionController,
                            themeColors: colors
                        )
                        if case .loaded(let loadedURL) = controller.state,
                           !webView.isLoading,
                           controller.activeDocumentURL == loadedURL,
                           let finished = lastFinishedDocument,
                           finished.url == loadedURL,
                           finished.revision == controller.activeContentRevision {
                            bridge.handleDocumentWillLoad(
                                documentURL: loadedURL,
                                contentRevision: controller.activeContentRevision,
                                retryNonce: parent.retryNonce
                            )
                            bridge.handleDocumentNavigationDidFinish(
                                documentURL: loadedURL,
                                contentRevision: controller.activeContentRevision
                            )
                        }
                    }
                } else {
                    passageBridge?.syncSelectionController(selectionController, themeColors: colors)
                }
            } else if let existing = passageBridge {
                existing.invalidate()
                passageBridge = nil
            }
        }

        func sync(documentURL: URL, libraryRootURL: URL, contentRevision: String?) {
            guard controller.willStartLoad(
                documentURL: documentURL, libraryRootURL: libraryRootURL, contentRevision: contentRevision
            ) else { return }
            lastFinishedDocument = nil
            // Reusing compiled rules can skip the controller's preparing state.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.controller.activeDocumentURL == documentURL,
                      self.controller.activeContentRevision == contentRevision,
                      self.lastFinishedDocument == nil,
                      case .loaded = self.controller.state else { return }
                self.parent.onStateChange(.preparing)
            }
            passageBridge?.handleDocumentWillLoad(
                documentURL: documentURL, contentRevision: contentRevision, retryNonce: parent.retryNonce
            )
            controller.load(documentURL: documentURL, libraryRootURL: libraryRootURL, contentRevision: contentRevision)
        }

        func invalidate() {
            lastFinishedDocument = nil
            passageBridge?.invalidate()
            passageBridge = nil
            controller.onStateChange = nil
            controller.onBlockedNavigation = nil
            controller.onMissingAssets = nil
            controller.onDocumentNavigationDidFinish = nil
            controller.invalidate()
            webView = nil
        }
    }
}
