import NeonInkCore
import NeonInkRendering
import SwiftUI
import UniformTypeIdentifiers

extension LinkChoice {
    var singleAttachment: DocumentID? {
        guard candidates.count == 1, let target = candidates.first, target.isWikiAttachment else { return nil }
        return target
    }
}

struct AttachmentPreview: View {
    let store: AppStore
    let choice: LinkChoice
    let target: DocumentID

    @State private var transfer = AttachmentTransfer()
    @State private var attempt = 0

    private var symbol: String {
        guard let type = UTType(filenameExtension: (target.fileName as NSString).pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .commaSeparatedText) || type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .pdf) || type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 30)).foregroundStyle(Color.accentColor)
                    .frame(width: 42).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(target.fileName).font(.title2.weight(.semibold))
                    Text([store.libraryLabel(for: target.libraryID), target.directoryPath].filter { !$0.isEmpty }.joined(separator: "  ›  "))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1).truncationMode(.middle)
                .help(target.relativePath)
            }
            if let caption = WikiLink.decode(choice.href)?.caption {
                Text(caption).lineLimit(3).truncationMode(.tail).help(caption)
            }
            Group {
                switch transfer.state {
                case .changed: Text("The note or library changed. Close this window and follow the link again.")
                case .checking: Text("Checking availability…")
                case .local:
                    if !target.canOpenWikiAttachment { Text("Open this file from Finder.").foregroundStyle(.secondary) }
                case .cloudOnly: Label("This file is in iCloud Drive.", systemImage: "icloud")
                case .downloading:
                    HStack { ProgressView().controlSize(.small); Text("Downloading from iCloud Drive…") }
                case .missing: Text("File not found. Check its name and folder.")
                case .inaccessible: Text("Neon Ink can’t access this file. Check its permissions in Finder.")
                case .unavailable: Text("This file isn’t available on this Mac. Check its status in Finder.")
                case .failed: Text("Couldn’t download from iCloud. Check your connection and retry.")
                }
            }.fixedSize(horizontal: false, vertical: true)
            HStack {
                if transfer.state == .local, target.canOpenWikiAttachment { reveal }
                Spacer()
                Button("Close") { store.pendingLinkChoice = nil }.keyboardShortcut(.cancelAction)
                switch transfer.state {
                case .checking, .downloading, .changed: EmptyView()
                case .local:
                    if target.canOpenWikiAttachment {
                        Button("Open") { store.followLink(target, from: choice) }.keyboardShortcut(.defaultAction)
                    } else { reveal.keyboardShortcut(.defaultAction) }
                default:
                    Button(transfer.state == .cloudOnly ? "Download" : "Retry") { attempt += 1 }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22).frame(width: 460)
        .task(id: attempt) {
            let requested = attempt == 0 ? AttachmentAction.target(choice.href, from: choice.source) == target.relativePath :
                transfer.state == .cloudOnly || transfer.state == .failed
            await transfer.update(store: store, choice: choice, target: target, download: requested)
        }
    }

    private var reveal: some View {
        Button("Reveal in Finder") { store.followLink(target, from: choice, reveal: true) }
    }
}
