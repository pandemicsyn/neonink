import AppKit
import NeonInkCore
import NeonInkLinks
import NeonInkRendering

extension NoteLink.Heading {
    func matchIndex(in matches: Int) -> Int? {
        guard let occurrence else { return matches == 1 ? 0 : nil }
        guard matches == count, occurrence > 0, occurrence <= matches else { return nil }
        return occurrence - 1
    }
}

extension AppSceneCoordinator {
    func installFileOpens(_ queue: FileOpenQueue, store: AppStore) {
        files.store = store
        store.incomingFiles = queue
        queue.install(whenReady: { [files] in
            !files.quitting && !store.showsBearImport && !store.showsVaultImport
        }) { [weak self] url in
            guard let self, !isTerminating else { return }
            NSApp?.activate()
            store.showsTagBrowser = false
            store.showsGettingStarted = false
            store.showsSampleQuestion = false
            if url.isFileURL {
                do { try await openMarkdownFile(url) }
                catch { NSAlert(error: error).runModal() }
            } else {
                guard files.pendingLink == nil else { return }
                _ = openMainWindow()
                await store.openNoteLink(url) { [files] file, heading in
                    // Links can arrive from a website. Never inspect an outside
                    // path until confirmed. Only one request can prompt at a time.
                    files.pendingLink = .init(url: file, heading: heading)
                }
            }
        }
    }

    func openApprovedLink(_ request: MarkdownWindows.PendingLink) async {
        guard let store = files.store, !isTerminating, !files.quitting else { return }
        let libraries = store.libraries
        do {
            let target = try await Task.detached(priority: .userInitiated) {
                try MarkdownTarget.resolve(request.url, libraries: libraries)
            }.value
            guard !isTerminating, !files.quitting, !Task.isCancelled else { return }
            guard target.url.standardizedFileURL.path == request.url.standardizedFileURL.path else {
                store.showBanner("The file location doesn’t match the link. Check the file in Finder before opening it.", kind: .warning)
                return
            }
            // A new library or a differently spelled volume path can change the
            // match. Go through the normal pinned checks before reading it.
            if target.connected {
                let link = NoteLink(library: target.id.libraryID, path: target.id.relativePath,
                                    heading: request.heading.map { .init(title: $0) })
                guard let url = link.url else { throw FileOpenError("Invalid note link.") }
                await store.openNoteLink(url)
            } else {
                let enclosing = store.libraries.filter { LibraryFileSystem.relativePath(from: $0.rootURL, to: target.url) != nil }
                guard enclosing.isEmpty else {
                    if enclosing.count == 1, let library = enclosing.first {
                        let name = store.libraryLabel(for: library.id)
                        throw FileOpenError("This file is inside “\(name)”. Check which files it skips.")
                    }
                    throw FileOpenError("This file is inside a library. Check which files that library skips.")
                }
                _ = try await files.openIfStandalone(target, heading: request.heading.map { .init(title: $0) })
            }
        } catch { store.showBanner(error.localizedDescription, kind: .warning) }
    }
}

extension AppStore {
    /// A link clicked in a document goes through the same confirmation and
    /// draft checks as a link opened by another application.
    func enqueueNoteLink(_ href: String) -> Bool {
        guard let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "neonink", let incomingFiles else { return false }
        incomingFiles.enqueue([url])
        return true
    }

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

    func openNoteLink(_ url: URL, openStandalone: ((URL, String?) async -> Void)? = nil) async {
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
        if matches.isEmpty, link.library == nil, let openStandalone {
            guard link.heading?.occurrence == nil else {
                showBanner("For a file outside a library, use a unique heading title.", kind: .warning)
                return
            }
            await openStandalone(URL(filePath: link.path, directoryHint: .notDirectory), link.heading?.title)
            return
        }
        guard matches.count == 1, let id = matches.first else {
            showBanner(matches.isEmpty ? "This note needs a connected library. Add or reconnect its folder first."
                : "Several libraries contain this path. Copy a link from the intended library.", kind: .warning)
            return
        }
        guard !offlineLibraryIDs.contains(id.libraryID) else {
            showBanner("This library is offline. Reconnect it and try again.", kind: .warning)
            return
        }
        guard !Task.isCancelled else { return }
        let navigation = NavigationEntry(documentID: id, anchor: nil, mode: .read, linkHeading: link.heading)
        startDocumentOpen(DocumentOpenRequest(id: id, navigation: navigation, external: .noteLink))
        await loadTask?.value
        await renderTask?.value
    }

    static func missingHeadingMessage(_ heading: String, hasOutline: Bool) -> String {
        hasOutline
            ? "We couldn’t find “\(heading)”. Check the outline for a new title."
            : "We couldn’t find “\(heading)”. Try Find in Document."
    }

    func resolveLinkHeading(_ target: NoteLink.Heading, in rendered: RenderedMarkdownDocument) -> RenderedHeading? {
        let matches = rendered.headings.filter { $0.outline.title == target.title }
        guard let index = target.matchIndex(in: matches.count) else {
            let hasOutline = !rendered.headings.isEmpty
            showBanner(matches.isEmpty
                ? Self.missingHeadingMessage(target.title, hasOutline: hasOutline)
                : "This heading repeats or has changed. Choose a section in the outline.", kind: .warning)
            if hasOutline { selectInspector(.outline) }
            return nil
        }
        return matches[index]
    }
}
