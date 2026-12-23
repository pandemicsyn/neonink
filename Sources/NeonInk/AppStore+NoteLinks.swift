import AppKit
import NeonInkCore
import NeonInkLinks
import NeonInkRendering

@MainActor
final class NoteLinkQueue {
    private var pending: [URL] = []
    private var draining = false
    var handle: ((URL) async -> Void)? { didSet { drain() } }

    func enqueue(_ urls: [URL]) {
        pending.append(contentsOf: urls.prefix(32 - pending.count))
        drain()
    }

    private func drain() {
        guard !draining, !pending.isEmpty, let handle else { return }
        draining = true
        Task {
            defer { draining = false }
            while !pending.isEmpty { await handle(pending.removeFirst()) }
        }
    }
}

extension AppStore {
    func noteLink(for id: DocumentID, heading: OutlineHeading? = nil) -> URL? {
        guard currentDocumentID == id, let loadedDocument, loadedDocument.id == id,
              id.format == .markdown, noteDrafts.active == nil else { return nil }
        var target: NoteLink.Heading?
        if let heading {
            let matches = loadedDocument.outline.filter { $0.title == heading.title }
            guard let index = matches.firstIndex(of: heading) else { return nil }
            target = matches.count == 1 ? .init(title: heading.title)
                : .init(title: heading.title, occurrence: index + 1, count: matches.count)
        }
        return NoteLink(library: id.libraryID, path: id.relativePath, heading: target).url
    }

    func copyNoteLink(_ id: DocumentID, heading: OutlineHeading? = nil) {
        guard let url = noteLink(for: id, heading: heading) else {
            showBanner("Couldn’t create a link to this note.", kind: .warning)
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(url.absoluteString, forType: .string) {
            showBanner(heading == nil ? "Note link copied." : "Heading link copied.")
        } else { showBanner("Couldn’t copy the link.", kind: .warning) }
    }

    func openNoteLink(_ url: URL) async {
        guard let link = NoteLink(url) else {
            showBanner("Invalid Neon Ink link. Copy a new link from the note title.", kind: .warning)
            return
        }
        let matches = libraries.compactMap { library -> DocumentID? in
            if let id = link.library {
                return library.id == id ? DocumentID(libraryID: id, relativePath: link.path) : nil
            }
            let prefix = library.rootPath == "/" ? "/" : library.rootPath + "/"
            guard let suffix = LibraryFileSystem.pathSuffix(link.path, afterFolderPrefix: prefix) else { return nil }
            return DocumentID(libraryID: library.id, relativePath: String(suffix))
        }
        guard matches.count == 1, let id = matches.first, let library = library(for: id.libraryID) else {
            showBanner(matches.isEmpty ? "This note needs a connected library. Add or reconnect its folder first."
                : "Several libraries contain this path. Copy a link from the intended library.", kind: .warning)
            return
        }
        guard !offlineLibraryIDs.contains(id.libraryID) else {
            showBanner("This library is offline. Reconnect it and try again.", kind: .warning)
            return
        }
        let available = await Task.detached {
            WikiLibrary(library: library, source: id).file(id.relativePath) != nil
        }.value
        guard available, let live = self.library(for: id.libraryID), live.rootPath == library.rootPath,
              live.rootIdentity == library.rootIdentity, live.exclusions == library.exclusions,
              !offlineLibraryIDs.contains(id.libraryID) else {
            showBanner("Note unavailable. Download cloud files first, then check the path and library exclusions.", kind: .warning)
            return
        }
        guard !Task.isCancelled else { return }
        guard sourceEditor.session.conflict == nil, !sourceEditor.hasUnpersistedBuffer, !sourceEditor.session.hasUnsavedChanges,
              noteDrafts.active == nil, !isDocumentChangesPresented else {
            showBanner("Finish your current edit or comparison, then open the link again.", kind: .warning)
            return
        }
        openDocument(id, navigation: NavigationEntry(documentID: id, anchor: nil, mode: .read, linkHeading: link.heading))
        await loadTask?.value
        await renderTask?.value
    }

    func resolveLinkHeading(_ target: NoteLink.Heading, in rendered: RenderedMarkdownDocument) -> Int? {
        let matches = rendered.headings.filter { $0.outline.title == target.title }
        if let n = target.occurrence, matches.count == target.count, matches.indices.contains(n - 1) {
            return matches[n - 1].range.location
        }
        guard matches.count == 1, target.occurrence == nil else {
            showBanner(matches.isEmpty ? "Heading not found. Check the outline for its new title."
                : "This heading repeats or has changed. Choose a section in the outline.", kind: .warning)
            selectInspector(.outline)
            return nil
        }
        return matches[0].range.location
    }
}
