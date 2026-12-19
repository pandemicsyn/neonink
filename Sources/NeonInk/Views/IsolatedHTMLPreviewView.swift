import AppKit
import SwiftUI
import WebKit
import NeonInkCore

struct IsolatedHTMLPreviewView: View {
    let documentURL: URL
    let libraryRootURL: URL
    let contentRevision: String?
    let colors: ThemePaletteColors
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
        onBlockedNavigation: @escaping (String) -> Void,
        onViewSource: @escaping () -> Void,
        onStateChange: @escaping (IsolatedHTMLPreviewState) -> Void,
        onDocumentNavigationDidFinish: ((URL, String?) -> Void)? = nil
    ) {
        self.documentURL = documentURL
        self.libraryRootURL = libraryRootURL
        self.contentRevision = contentRevision
        self.colors = colors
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
                retryNonce: retryNonce,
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
    let retryNonce: Int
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
        context.coordinator.sync(
            documentURL: documentURL,
            libraryRootURL: libraryRootURL,
            contentRevision: contentRevision,
            retryNonce: retryNonce
        )
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.controller.invalidate()
    }

    @MainActor
    final class Coordinator {
        var parent: IsolatedHTMLWebViewRepresentable
        let controller: IsolatedHTMLPreviewController
        private var lastRetryNonce: Int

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
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard self.controller.activeDocumentURL == finishedURL,
                          self.controller.activeContentRevision == finishedRevision else {
                        return
                    }
                    self.parent.onDocumentNavigationDidFinish(finishedURL, finishedRevision)
                }
            }
        }

        func attach(webView: WKWebView) {
            controller.attach(webView: webView)
        }

        func sync(documentURL: URL, libraryRootURL: URL, contentRevision: String?, retryNonce: Int) {
            if retryNonce != lastRetryNonce {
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
    }
}
