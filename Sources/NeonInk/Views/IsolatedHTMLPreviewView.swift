import AppKit
import NeonInkCore
import SwiftUI
import WebKit

struct IsolatedHTMLPreviewView: View {
    let documentURL: URL
    let libraryRootURL: URL
    let contentRevision: String?
    let colors: ThemePaletteColors
    let passageSelectionController: PassageSelectionController?
    let onBlockedNavigation: (String) -> Void
    let onViewSource: () -> Void
    let onStateChange: (IsolatedHTMLPreviewState) -> Void
    let onDocumentNavigationDidFinish: ((URL, String?) -> Void)?

    @State private var previewState: IsolatedHTMLPreviewState = .preparing
    @State private var retryNonce: Int = 0

    init(
        documentURL: URL,
        libraryRootURL: URL,
        contentRevision: String? = nil,
        colors: ThemePaletteColors,
        passageSelectionController: PassageSelectionController? = nil,
        onBlockedNavigation: @escaping (String) -> Void,
        onViewSource: @escaping () -> Void,
        onStateChange: @escaping (IsolatedHTMLPreviewState) -> Void,
        onDocumentNavigationDidFinish: ((URL, String?) -> Void)? = nil
    ) {
        self.documentURL = documentURL
        self.libraryRootURL = libraryRootURL
        self.contentRevision = contentRevision
        self.colors = colors
        self.passageSelectionController = passageSelectionController
        self.onBlockedNavigation = onBlockedNavigation
        self.onViewSource = onViewSource
        self.onStateChange = onStateChange
        self.onDocumentNavigationDidFinish = onDocumentNavigationDidFinish
    }

    private var isFailed: Bool {
        if case .failed = previewState {
            return true
        }
        return false
    }

    var body: some View {
        ZStack {
            IsolatedHTMLWebViewRepresentable(
                documentURL: documentURL,
                libraryRootURL: libraryRootURL,
                contentRevision: contentRevision,
                colors: colors,
                retryNonce: retryNonce,
                passageSelectionController: passageSelectionController,
                onBlockedNavigation: onBlockedNavigation,
                onStateChange: { newState in
                    previewState = newState
                    onStateChange(newState)
                },
                onDocumentNavigationDidFinish: { url, revision in
                    onDocumentNavigationDidFinish?(url, revision)
                }
            )
            .opacity(isFailed ? 0 : 1)
            .allowsHitTesting(!isFailed)
            .accessibilityHidden(isFailed)

            if case .failed(let failure) = previewState {
                failedFallbackView(failure: failure)
            } else if previewState == .preparing {
                preparingOverlay
            }
        }
        .background(colors.readerBackground.swiftUIColor)
    }

    private var preparingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Preparing isolated HTML preview…")
                .font(.system(size: 13))
                .foregroundStyle(colors.mutedText.swiftUIColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(colors.readerBackground.swiftUIColor)
    }

    private func failedFallbackView(failure: IsolatedHTMLPreviewFailure) -> some View {
        VStack(spacing: 18) {
            Spacer()

            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 36, weight: .regular))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                Text(failure.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text(failure.message)
                    .font(.system(size: 13))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 440)
            }

            HStack(spacing: 8) {
                Button {
                    onViewSource()
                } label: {
                    Label("View Source", systemImage: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.windowBackground.swiftUIColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(colors.accent.swiftUIColor)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("View Source")
                .accessibilityHint("Inspect the HTML file safely in source view")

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
                .accessibilityLabel("Retry Isolated Preview")
                .accessibilityHint("Attempt to compile WebKit remote-blocking rules again")

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([documentURL])
                } label: {
                    Label("Reveal in Finder", systemImage: "finder")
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
                .accessibilityLabel("Reveal in Finder")
                .accessibilityHint("Show this HTML file in Finder without modifying it")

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
                .accessibilityLabel("Open in Default App")
                .accessibilityHint("Open this HTML file in its default macOS application")
            }

            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(colors.readerBackground.swiftUIColor)
    }
}

private struct IsolatedHTMLWebViewRepresentable: NSViewRepresentable {
    let documentURL: URL
    let libraryRootURL: URL
    let contentRevision: String?
    let colors: ThemePaletteColors
    let retryNonce: Int
    let passageSelectionController: PassageSelectionController?
    let onBlockedNavigation: (String) -> Void
    let onStateChange: (IsolatedHTMLPreviewState) -> Void
    let onDocumentNavigationDidFinish: (URL, String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = HTMLIsolation.makeIsolatedWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = false
        webView.setAccessibilityLabel("Isolated HTML report preview")

        context.coordinator.attach(webView: webView)
        context.coordinator.syncPassageSelectionController(
            passageSelectionController,
            colors: colors
        )
        context.coordinator.sync(
            documentURL: documentURL,
            libraryRootURL: libraryRootURL,
            contentRevision: contentRevision,
            retryNonce: retryNonce
        )
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncPassageSelectionController(
            passageSelectionController,
            colors: colors
        )
        context.coordinator.sync(
            documentURL: documentURL,
            libraryRootURL: libraryRootURL,
            contentRevision: contentRevision,
            retryNonce: retryNonce
        )
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    @MainActor
    final class Coordinator {
        var parent: IsolatedHTMLWebViewRepresentable
        let controller: IsolatedHTMLPreviewController
        private weak var webView: WKWebView?
        private var passageBridge: PassageHTMLWebViewBridge?
        private var lastRetryNonce: Int
        private var lastFinishedDocument: (url: URL, revision: String?)?

        init(_ parent: IsolatedHTMLWebViewRepresentable) {
            self.parent = parent
            self.lastRetryNonce = parent.retryNonce
            self.controller = IsolatedHTMLPreviewController()

            self.controller.onBlockedNavigation = { [weak self] message in
                self?.parent.onBlockedNavigation(message)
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
                    break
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
                    self.parent.onDocumentNavigationDidFinish(finishedURL, finishedRevision)
                }
            }
            self.controller.onNavigationDidFail = { [weak self] error in
                guard let self else { return }
                self.lastFinishedDocument = nil
                self.passageBridge?.handlePreviewFailure(reason: error.localizedDescription)
            }
        }

        func attach(webView: WKWebView) {
            self.webView = webView
            controller.attach(webView: webView)
            if let bridge = passageBridge {
                bridge.attach(
                    webView: webView,
                    selectionController: parent.passageSelectionController,
                    themeColors: parent.colors
                )
            }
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
                                retryNonce: lastRetryNonce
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

        func sync(documentURL: URL, libraryRootURL: URL, contentRevision: String?, retryNonce: Int) {
            let isRetry = (retryNonce != lastRetryNonce)
            let willTriggerLoad = isRetry
                || controller.activeDocumentURL != documentURL
                || controller.activeLibraryRootURL != libraryRootURL
                || controller.activeContentRevision != contentRevision
                || controller.state == .idle

            if willTriggerLoad {
                lastFinishedDocument = nil
                passageBridge?.handleDocumentWillLoad(
                    documentURL: documentURL,
                    contentRevision: contentRevision,
                    retryNonce: retryNonce
                )
            }

            if isRetry {
                lastRetryNonce = retryNonce
                controller.load(
                    documentURL: documentURL,
                    libraryRootURL: libraryRootURL,
                    contentRevision: contentRevision,
                    forceReload: true
                )
            } else {
                controller.load(
                    documentURL: documentURL,
                    libraryRootURL: libraryRootURL,
                    contentRevision: contentRevision
                )
            }
        }

        func invalidate() {
            lastFinishedDocument = nil
            passageBridge?.invalidate()
            passageBridge = nil
            controller.invalidate()
            webView = nil
        }
    }
}
