import NeonInkCore
import NeonInkRendering
import SwiftUI

struct DocumentDownloadNotice: View {
    let store: AppStore
    let download: DocumentDownload
    @State private var slow = false

    private var message: String {
        let name = download.request.id.fileName
        switch download.phase {
        case .offered: return "“\(name)” is in iCloud."
        case .ready: return "“\(name)” is ready to open."
        case .waiting: return "Downloading “\(name)” from iCloud…"
        case .failed(.missing): return "Can’t find “\(name)”. Check its location in Finder."
        case .failed(.inaccessible): return "Can’t access “\(name)”. Check file permissions."
        case .failed(.timedOut): return "“\(name)” is taking longer than expected."
        case .failed: return "Couldn’t download “\(name)”. Check your connection."
        }
    }

    private var action: String {
        switch download.phase {
        case .offered: "Download"
        case .ready: "Open"
        case .failed: "Retry"
        case .waiting: "Cancel"
        }
    }

    var body: some View {
        let colors = store.activeColors
        let waiting = download.phase == .waiting
        if !waiting || slow {
            let symbol = download.phase == .ready ? "checkmark.circle" : waiting ? "icloud" : "icloud.and.arrow.down"
            DownloadNoticeRow(store: store, symbol: symbol, message: message) {
                if waiting {
                    Button(action) { store.cancelPendingOpen() }
                        .help("Stop waiting for this file. iCloud may finish downloading it.")
                } else {
                    Button(action) { store.retryDocumentDownload() }
                    Button("Dismiss", systemImage: "xmark") { store.cancelPendingOpen() }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }
            .overlay(alignment: .top) {
                if waiting {
                    ReaderAurora(accent: colors.accent.swiftUIColor, label: "Downloading from iCloud", delay: .zero)
                }
            }
        } else {
            Color.clear.frame(height: 0)
                .task {
                    try? await Task.sleep(for: ReaderAurora.delay)
                    if !Task.isCancelled { slow = true }
                }
        }
    }
}

struct DownloadNoticeRow<Actions: View>: View {
    let store: AppStore
    let symbol: String
    let message: String
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(message).lineLimit(3).truncationMode(.middle)
            Spacer(minLength: 0)
            actions
        }
        .controlSize(.small).font(.callout)
        .foregroundStyle(store.activeColors.text.swiftUIColor)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(store.activeColors.sidebarBackground.swiftUIColor)
        .overlay(alignment: .bottom) { Divider() }
    }
}
