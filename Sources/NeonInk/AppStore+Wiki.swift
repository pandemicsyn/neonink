import AppKit
import NeonInkCore
import NeonInkRendering

extension AppStore {
    func followWiki(_ link: WikiLink, source: DocumentID, library: LibraryRecord, retry: Bool = false) {
        guard !offlineLibraryIDs.contains(library.id) else {
            unavailableReference(link.href)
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
        let drive = ICloudDrive.current
        wikiTask = Task { [weak self] in
            let lookup = Task.detached(priority: .userInitiated) {
                let index = await inventory.value
                let aliases = try? await coordinator.currentIndex()?.aliases(in: library.id)
                let notes = index.targets(link, from: source.relativePath, indexedAliases: aliases ?? [:])
                if retry {
                    let refreshed = context.retryNoteIndex(matching: link).targets(link, from: source.relativePath)
                    let available = Set(refreshed + notes.filter {
                        let state = drive.metadata(in: library, relativePath: $0)
                        return state.isLocal || state.needsDownload
                    })
                    if !available.isEmpty { return available.sorted() }
                } else if !notes.isEmpty { return notes }
                return context.attachmentIndex(matching: link).targets(link, from: source.relativePath)
            }
            let paths = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
            guard let self, !Task.isCancelled, currentDocumentID == source, currentDocumentRevision == revision,
                  let live = self.library(for: library.id), live.rootPath == library.rootPath, live.rootIdentity == library.rootIdentity,
                  live.exclusions == library.exclusions, !offlineLibraryIDs.contains(live.id) else { return }
            let candidates = paths.filter { !SearchExclusions.isExcluded(relativePath: $0, in: live) }.map { DocumentID(libraryID: library.id, relativePath: $0) }
            guard let first = candidates.first else {
                unavailableReference(link.href)
                return
            }
            let choice = LinkChoice(source: source, revision: revision, href: link.href, candidates: candidates, fragment: link.heading, library: live)
            if candidates.count == 1, !first.isWikiAttachment {
                openWiki(first, choice: choice, in: live)
            } else { pendingLinkChoice = choice }
        }
    }

    func openWiki(_ target: DocumentID, choice: LinkChoice, in library: LibraryRecord, reveal: Bool = false) {
        if !target.isWikiAttachment, ICloudDrive.current.metadata(in: library, relativePath: target.relativePath).needsDownload {
            openLinkedDocument(target, fragment: choice.fragment)
            return
        }
        guard let file = WikiLibrary(library: library, source: choice.source).file(target.relativePath) else {
            unavailableReference(choice.href, knownAttachment: target.isWikiAttachment)
            return
        }
        if target.isWikiAttachment {
            if reveal || !target.canOpenWikiAttachment {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            } else if !NSWorkspace.shared.open(file.url) {
                showBanner("Couldn’t open “\(target.fileName)”.", kind: .warning)
            }
        } else {
            openLinkedDocument(target, fragment: choice.fragment)
        }
    }
}

extension DocumentID {
    var isWikiAttachment: Bool { DocumentFormat.from(fileExtension: (fileName as NSString).pathExtension) == nil }

    var canOpenWikiAttachment: Bool {
        ["pdf", "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "mov", "mp4", "m4a", "mp3", "wav", "txt"].contains((fileName as NSString).pathExtension.lowercased())
    }
}

extension AppStore {
    func navigationEntry(_ id: DocumentID) -> NavigationEntry {
        passageSelection.flushReadingPosition()
        sourceEditor.readingPosition.flush()
        let reading = themes.readingSession.map(\.usualMode).flatMap { $0 == .read || sourceEditor.isEditing ? nil : $0 }
        let mode = reading ?? sourceEditor.mode
        let inspector = NavigationEntry.Inspector(tab: selectedInspectorTab, visible: showOutline,
                                                  filter: backlinkNavigation.filter, mentionID: backlinkNavigation.selectedID)
        // Let Back retry the lookup. A fallback viewport or selection would
        // override the anchor even if the next read succeeds.
        if readingPositionUnresolved {
            return NavigationEntry(documentID: id, anchor: nil, mode: mode, inspector: inspector)
        }
        // Rendered offsets don't belong in the editor this entry returns to.
        if reading != nil {
            return NavigationEntry(documentID: id, anchor: currentLiveAnchor, mode: mode, inspector: inspector)
        }
        let view: NSTextView? = mode == .read ? passageSelection.linkView : sourceEditor.readingPosition.view
        let selection: NSRange?
        if mode == .read, let reader = (view as? NeonInkTextView)?.reader, let view {
            selection = reader.projection.selection(view.selectedRange())
        } else {
            selection = mode == .read ? view?.selectedRange() : sourceEditor.selection.nsRange
        }
        return NavigationEntry(documentID: id, anchor: currentLiveAnchor, mode: mode,
                               revision: currentDocumentRevision, selection: selection, viewport: view?.visibleRect,
                               editorViewport: sourceEditor.readingPosition.view.flatMap { MarkdownViewport.capture(in: $0) },
                               inspector: inspector)
    }

    func openLinkedDocument(_ target: DocumentID, fragment: String?) {
        guard target != currentDocumentID else {
            if let fragment { followHeading(fragment) }
            return
        }
        let entry = NavigationEntry(documentID: target, anchor: nil, mode: fragment?.isEmpty == false ? .read : sourceEditor.mode)
        openDocument(target, targetSlug: fragment, navigation: entry)
    }

    func restoreInspector(_ context: NavigationEntry.Inspector?) {
        guard let context else { return }
        selectedInspectorTab = context.tab
        showOutline = context.visible
        backlinkNavigation.filter = context.filter
        backlinkNavigation.selectedID = context.mentionID
        if context.visible, context.tab == .backlinks { refreshBacklinksForCurrentDocument() }
    }

    func restoreNavigation(_ entry: NavigationEntry) {
        let previousMode = sourceEditor.mode
        if entry.documentID == currentDocumentID, sourceEditor.isEditing,
           let mode = entry.mode, mode != .read {
            sourceEditor.selectMode(mode)
        }
        if entry.documentID == currentDocumentID, entry.mode == sourceEditor.mode {
            restoreInspector(entry.inspector)
            if sourceEditor.isEditing {
                if entry.revision != currentDocumentRevision, let anchor = entry.anchor {
                    let snapshot = AnchorDocumentSnapshot.markdownSource(sourceEditor.text)
                    let offset = snapshot.sourceOffset(for: anchor, rendered: nil, revision: nil)
                    sourceEditor.selection = EditorSelection(location: offset)
                    sourceEditor.readingPosition.reveal(sourceEditor.selection)
                } else if let selection = entry.selection {
                    sourceEditor.selection = EditorSelection(nsRange: selection)
                    sourceEditor.readingPosition.reveal(sourceEditor.selection)
                }
                if previousMode != entry.mode {
                    sourceEditor.readingPosition.view?.pendingHistoryRestore = { [weak self] in
                        self?.sourceEditor.readingPosition.restore(entry)
                    }
                } else {
                    sourceEditor.readingPosition.restore(entry)
                }
            } else if let anchor = entry.anchor {
                passageSelection.returningSelection = entry
                restoreReadingPosition(anchor)
                scrollRequestRevision &+= 1
            }
            return
        }
        openDocument(entry.documentID, recordHistory: false, targetAnchor: entry.anchor, navigation: entry)
    }

    func followHeading(_ heading: String) {
        guard let id = currentDocumentID else { return }
        if heading.isEmpty {
            history.record(navigationEntry(id))
            readingPositionUnresolved = false
            if sourceEditor.isEditing {
                sourceEditor.selection = EditorSelection(location: 0)
                sourceEditor.readingPosition.reveal(sourceEditor.selection)
            } else {
                pendingScrollTarget = .characterOffset(0)
                scrollRequestRevision += 1
            }
            return
        }
        if sourceEditor.isEditing {
            let headings = SourceHeadingExtractor.readerHeadings(in: sourceEditor.text, dialect: loadedDocument?.dialect ?? MarkdownDialect())
            let saved = renderedDocument?.heading(forSlug: heading)?.outline
            let mapped = saved.flatMap { outline in
                headings.first { $0.index == outline.index && $0.title == outline.title }
            }
            guard let entry = SourceHeadingExtractor.resolve(heading, in: headings) ?? mapped else {
                showBanner(Self.missingHeadingMessage(heading, hasOutline: !headings.isEmpty), kind: .warning)
                return
            }
            history.record(navigationEntry(id))
            let selection = EditorSelection(location: entry.utf16Range.location)
            sourceEditor.selection = selection
            sourceEditor.readingPosition.reveal(selection)
            sourceEditor.readingPosition.view?.folding?.arrive(at: selection.location)
        } else if let match = renderedDocument?.heading(forSlug: heading) {
            history.record(navigationEntry(id))
            jumpToHeading(match.outline)
        } else {
            showBanner(Self.missingHeadingMessage(heading, hasOutline: !(renderedDocument?.headings.isEmpty ?? true)), kind: .warning)
        }
    }
}
