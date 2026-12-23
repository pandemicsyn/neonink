import NeonInkCore
import SwiftUI

struct LinkChoice: Identifiable {
    let id = UUID()
    let source: DocumentID
    let revision: String?
    let href: String
    let candidates: [DocumentID]
    let fragment: String?
    let library: LibraryRecord
}

extension AppStore {
    func followLink(_ target: DocumentID, from choice: LinkChoice, reveal: Bool = false) {
        guard pendingLinkChoice?.id == choice.id else { return }
        pendingLinkChoice = nil
        guard choice.source == currentDocumentID, choice.revision == currentDocumentRevision,
              let live = library(for: choice.source.libraryID), live.rootPath == choice.library.rootPath,
              live.rootIdentity == choice.library.rootIdentity, !offlineLibraryIDs.contains(live.id),
              target.libraryID == live.id, choice.candidates.contains(target), !SearchExclusions.isExcluded(relativePath: target.relativePath, in: live) else {
            showBanner("The link or library changed. Follow the link again.", kind: .warning)
            return
        }

        if WikiLink.decode(choice.href) != nil {
            openWiki(target, choice: choice, in: live, reveal: reveal)
            return
        }
        let resolved = LibraryFileSystem.resolveLink(href: choice.href, from: choice.source, in: live)
        let stillAvailable = switch resolved {
        case .libraryDocument(let id, _): id == target
        case .ambiguous(let ids, _): ids.contains(target)
        default: false
        }
        guard stillAvailable else {
            showBanner("That document is no longer available. Follow the link again.", kind: .warning)
            return
        }
        openDocument(target, recordHistory: true, targetSlug: choice.fragment)
    }
}

struct LinkChoiceView: View {
    let store: AppStore
    let choice: LinkChoice

    var body: some View {
        if let target = choice.singleAttachment {
            AttachmentPreview(store: store, choice: choice, target: target)
        } else {
            chooser
        }
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(choice.candidates.count == 1 ? "File attachment" : "Which file should open?").font(.title2.weight(.semibold))
            Text(WikiLink.decode(choice.href)?.raw ?? "The link “\(choice.href)” matches more than one file in \(choice.library.displayName).")
                .lineLimit(3).truncationMode(.middle).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack {
                    ForEach(choice.candidates, id: \.self) { target in
                        if target.isWikiAttachment {
                            HStack {
                                Text(target.relativePath).lineLimit(2).truncationMode(.middle)
                                Spacer()
                                Button("Reveal in Finder") { store.followLink(target, from: choice, reveal: true) }
                                if target.canOpenWikiAttachment { Button("Open") { store.followLink(target, from: choice) } }
                            }.padding(.vertical, 6)
                        } else {
                            Button {
                                store.followLink(target, from: choice)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(target.fileName).font(.headline).lineLimit(2).truncationMode(.middle)
                                    if !target.directoryPath.isEmpty {
                                        Text(target.directoryPath).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6).contentShape(Rectangle())
                            }
                            .accessibilityLabel(target.relativePath)
                            .help(target.relativePath)
                        }
                    }
                }
            }.frame(height: min(360, CGFloat(choice.candidates.count) * 68))
            HStack {
                Spacer()
                Button("Cancel") { store.pendingLinkChoice = nil }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(22).frame(width: 460)
    }
}
