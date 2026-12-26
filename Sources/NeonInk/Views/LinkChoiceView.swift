import NeonInkCore
import SwiftUI

struct LinkChoice: Identifiable {
    let id = UUID()
    let drive = ICloudDrive.current
    let source: DocumentID
    let revision: String?
    let href: String
    let candidates: [DocumentID]
    let fragment: String?
    let library: LibraryRecord

    var chooserTitle: String { "Open “\(WikiLink.decode(href)?.label ?? href)”" }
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

        if target.isWikiAttachment, choice.candidates.count > 1 {
            pendingLinkChoice = LinkChoice(source: choice.source, revision: choice.revision, href: choice.href, candidates: [target], fragment: nil, library: live)
            return
        }
        if target.isWikiAttachment || WikiLink.decode(choice.href) != nil {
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
            unavailableReference(choice.href)
            return
        }
        openLinkedDocument(target, fragment: choice.fragment)
    }
}

struct LinkChoiceView: View {
    let store: AppStore
    let choice: LinkChoice

    @State private var selected: DocumentID?
    @FocusState private var focused: Bool
    private let labels: DocumentLocations
    private let sharedName: String?
    private let repeatedNames: Set<String>

    init(store: AppStore, choice: LinkChoice) {
        self.store = store
        self.choice = choice
        _selected = State(initialValue: choice.candidates.count == 1 ? choice.candidates.first : nil)
        labels = DocumentLocations(groups: [choice.candidates])
        repeatedNames = Set(Dictionary(grouping: choice.candidates, by: \.fileName).filter { $0.value.count > 1 }.keys)
        let first = choice.candidates.first?.fileName
        sharedName = choice.candidates.allSatisfy { $0.fileName == first } ? first : nil
    }

    var body: some View {
        if let target = choice.singleAttachment {
            AttachmentPreview(store: store, choice: choice, target: target)
        } else {
            chooser
        }
    }

    private var chooser: some View {
        let wiki = WikiLink.decode(choice.href)
        return VStack(alignment: .leading, spacing: 12) {
            Text(choice.chooserTitle)
                .font(.title2.weight(.semibold)).lineLimit(2).truncationMode(.middle)
            Text(sharedName ?? wiki?.raw ?? choice.library.displayName)
                .lineLimit(2).truncationMode(.middle).help(wiki?.raw ?? choice.href)
            List(choice.candidates, id: \.self, selection: $selected) { target in
                let libraryName = store.library(for: target.libraryID) != nil
                    ? store.libraryLabel(for: target.libraryID)
                    : choice.library.displayName
                let row = Self.rowLabels(
                    for: target,
                    location: labels.location(target),
                    libraryName: libraryName,
                    repeatedNames: repeatedNames
                )
                let detail = sharedName == nil || target.directoryPath.isEmpty ? target.relativePath : target.directoryPath
                HStack(spacing: 10) {
                    Image(systemName: target.isWikiAttachment ? "paperclip" : "folder")
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(detail).font(.callout).lineLimit(2).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    if selected == target { Image(systemName: "checkmark").accessibilityHidden(true) }
                }
                .padding(.vertical, 5).contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.accessibilityLabel)
                .accessibilityAction { store.followLink(target, from: choice) }
                .help(target.relativePath).tag(target)
            }
            .listStyle(.inset).focused($focused)
            .frame(height: min(360, CGFloat(choice.candidates.count) * 56 + 16))
            .onAppear { focused = true }
            .onKeyPress(.return) {
                if let selected { store.followLink(selected, from: choice) }
                return .handled
            }
            HStack {
                Text("↑ ↓  Choose a file").font(.callout)
                Spacer()
                Button("Cancel") { store.pendingLinkChoice = nil }.keyboardShortcut(.cancelAction)
                Button(selected?.isWikiAttachment == true ? "Show Options" : "Open") {
                    if let selected { store.followLink(selected, from: choice) }
                }.keyboardShortcut(.defaultAction).disabled(selected == nil)
            }
        }
        .padding(22).frame(width: 530)
    }

    static func rowLabels(
        for target: DocumentID,
        location: String,
        libraryName: String,
        repeatedNames: Set<String>
    ) -> (title: String, accessibilityLabel: String) {
        let folder = target.directoryPath.isEmpty || location.isEmpty ? "Top level of \(libraryName)" : location
        let title = repeatedNames.contains(target.fileName) ? folder : target.fileName
        return (title, "\(title), \(target.relativePath)")
    }
}
