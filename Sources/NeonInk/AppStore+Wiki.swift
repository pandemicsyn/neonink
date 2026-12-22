import AppKit
import NeonInkCore

extension AppStore {
    func followWiki(_ link: WikiLink, source: DocumentID, library: LibraryRecord) {
        guard !offlineLibraryIDs.contains(library.id) else {
            showBanner("Reconnect this library to follow the link.", kind: .warning)
            return
        }
        let context = WikiLibrary(library: library, source: source)
        let revision = currentDocumentRevision
        let items = documentsByLibrary[library.id] ?? []
        let inventory = wikiIndexes[library.id] ?? Task.detached(priority: .userInitiated) {
            WikiIndex(paths: items.lazy.map(\.relativePath))
        }
        wikiIndexes[library.id] = inventory
        wikiTask?.cancel()
        let coordinator = searchCoordinator
        wikiTask = Task { [weak self] in
            let lookup = Task.detached(priority: .userInitiated) {
                let index = await inventory.value
                let aliases = try? await coordinator.currentIndex()?.aliases(in: library.id)
                let notes = index.targets(link, from: source.relativePath, indexedAliases: aliases ?? [:])
                if !notes.isEmpty || (link.path as NSString).pathExtension.isEmpty { return notes }
                return context.attachmentIndex().targets(link, from: source.relativePath)
            }
            let paths = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
            guard let self, !Task.isCancelled, currentDocumentID == source, currentDocumentRevision == revision,
                  let live = self.library(for: library.id), live.rootPath == library.rootPath, live.rootIdentity == library.rootIdentity,
                  live.exclusions == library.exclusions, !offlineLibraryIDs.contains(live.id) else { return }
            let candidates = paths.filter { !SearchExclusions.isExcluded(relativePath: $0, in: live) }.map { DocumentID(libraryID: library.id, relativePath: $0) }
            guard let first = candidates.first else {
                showBanner("“\(link.path)” isn’t available in this library.", kind: .warning)
                return
            }
            let choice = LinkChoice(source: source, revision: revision, href: link.href, candidates: candidates, fragment: link.heading, library: live)
            if candidates.count == 1, !first.isWikiAttachment {
                openWiki(first, choice: choice, in: live)
            } else { pendingLinkChoice = choice }
        }
    }

    func openWiki(_ target: DocumentID, choice: LinkChoice, in library: LibraryRecord, reveal: Bool = false) {
        guard let file = WikiLibrary(library: library, source: choice.source).file(target.relativePath) else {
            showBanner("“\(target.fileName)” is no longer available.", kind: .warning)
            return
        }
        if target.isWikiAttachment {
            if reveal || !target.canOpenWikiAttachment {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            } else if !NSWorkspace.shared.open(file.url) {
                showBanner("Couldn’t open “\(target.fileName)”.", kind: .warning)
            }
        } else if target == choice.source {
            guard let heading = choice.fragment else { return }
            if sourceEditor.isEditing, let entry = SourceHeadingExtractor.extractMarkdownHeadings(from: sourceEditor.text).first(where: { OutlineHeading.makeSlug(from: $0.title) == OutlineHeading.makeSlug(from: heading) }) {
                let selection = EditorSelection(location: entry.utf16Range.location)
                sourceEditor.selection = selection
                sourceEditor.readingPosition.reveal(selection)
            } else if let match = renderedDocument?.heading(forSlug: heading) {
                jumpToHeading(match.outline)
            } else { showBanner("Heading “\(heading)” was not found.", kind: .warning) }
        } else {
            openDocument(target, recordHistory: true, targetSlug: choice.fragment)
        }
    }
}

extension DocumentID {
    var isWikiAttachment: Bool { DocumentFormat.from(fileExtension: (fileName as NSString).pathExtension) == nil }

    var canOpenWikiAttachment: Bool {
        ["pdf", "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "mov", "mp4", "m4a", "mp3", "wav", "txt"].contains((fileName as NSString).pathExtension.lowercased())
    }
}
