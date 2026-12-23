import NeonInkCore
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
            if !target.canOpenWikiAttachment {
                Text("Open this file from Finder.").foregroundStyle(.secondary)
            }
            HStack {
                if target.canOpenWikiAttachment { reveal }
                Spacer()
                Button("Cancel") { store.pendingLinkChoice = nil }.keyboardShortcut(.cancelAction)
                if target.canOpenWikiAttachment {
                    Button("Open") { store.followLink(target, from: choice) }.keyboardShortcut(.defaultAction)
                } else {
                    reveal.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22).frame(width: 460)
    }

    private var reveal: some View {
        Button("Reveal in Finder") { store.followLink(target, from: choice, reveal: true) }
    }
}
