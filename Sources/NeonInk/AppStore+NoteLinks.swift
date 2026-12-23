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
                store.showBanner("This path redirects to a different file. Open the original in Finder.", kind: .warning)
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
                guard !store.libraries.contains(where: { LibraryFileSystem.relativePath(from: $0.rootURL, to: target.url) != nil }) else {
                    throw FileOpenError("Check the library exclusions before opening this link.")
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
        guard matches.count == 1, let id = matches.first, let library = library(for: id.libraryID) else {
            showBanner(matches.isEmpty ? "This note needs a connected library. Add or reconnect its folder first."
                : "Several libraries contain this path. Copy a link from the intended library.", kind: .warning)
            return
        }
        guard !offlineLibraryIDs.contains(id.libraryID) else {
            showBanner("This library is offline. Reconnect it and try again.", kind: .warning)
            return
        }
        let file = await Task.detached {
            WikiLibrary(library: library, source: id).file(id.relativePath)?.url
        }.value
        func isCurrent() -> Bool {
            guard let live = self.library(for: id.libraryID) else { return false }
            return live.rootPath == library.rootPath && live.rootIdentity == library.rootIdentity &&
                live.exclusions == library.exclusions && !offlineLibraryIDs.contains(id.libraryID)
        }
        guard let file, isCurrent() else {
            showBanner("Note unavailable. Download cloud files first, then check the path and library exclusions.", kind: .warning)
            return
        }
        guard !Task.isCancelled else { return }
        if let windows = standaloneWindows {
            let target = MarkdownTarget(url: file, scope: library, id: id, connected: true)
            do {
                if try await windows.openIfStandalone(target, heading: link.heading) { return }
            } catch {
                showBanner(error.localizedDescription, kind: .warning)
                return
            }
            guard !Task.isCancelled, !windows.quitting, isCurrent() else { return }
        }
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
        guard let index = target.matchIndex(in: matches.count) else {
            showBanner(matches.isEmpty ? "Heading not found. Check the outline for its new title."
                : "This heading repeats or has changed. Choose a section in the outline.", kind: .warning)
            selectInspector(.outline)
            return nil
        }
        return matches[index].range.location
    }
}
