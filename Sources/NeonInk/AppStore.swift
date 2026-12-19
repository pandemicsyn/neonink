import AppKit
import Foundation
import MarkdownKit
import NeonInkCore
import Observation
import SwiftUI

public struct StatusBanner: Identifiable, Equatable {
    public enum Kind: Equatable {
        case info
        case warning
    }

    public let id = UUID()
    public let kind: Kind
    public let message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }
}

public struct NavigationEntry: Equatable {
    public let documentID: DocumentID
    public let anchor: ReadingAnchor?
}

@MainActor
@Observable
public final class AppStore {
    public let persistence: PersistenceStore

    public var libraries: [LibraryRecord] = []
    public var documentsByLibrary: [UUID: [DocumentItem]] = [:]
    public var folderTreesByLibrary: [UUID: [FolderNode]] = [:]
    public var offlineLibraryIDs: Set<UUID> = []
    public var scanningLibraryIDs: Set<UUID> = []

    public var selectedSidebar: SidebarSelection = .allLibraries
    public var listFilterQuery: String = ""

    public var currentDocumentID: DocumentID?
    public var loadedDocument: LoadedDocument?
    public var renderedDocument: RenderedMarkdownDocument?
    public var isLoadingDocument: Bool = false
    public var isRenderingDocument: Bool = false

    public private(set) var presentationState: DocumentPresentationState = DocumentPresentationState()
    public var showOutline: Bool = true
    public var isDistractionFree: Bool = false

    public var presentationMode: ReaderPresentationMode {
        presentationState.presentationMode(for: loadedDocument)
    }

    public var showSourceView: Bool {
        presentationMode.isSourceMode
    }

    public var canToggleSourceView: Bool {
        presentationState.canToggleSourceView(for: loadedDocument)
    }

    public var isViewingIsolatedHTML: Bool {
        presentationMode.isIsolatedHTML
    }

    public var isQuickOpenPresented: Bool = false
    public var isSettingsPresented: Bool = false

    public var isFindPresented: Bool = false
    public var findQuery: String = ""
    public var findCaseSensitive: Bool = false
    public var findMatches: [NSRange] = []
    public var currentFindMatchIndex: Int = 0

    public var activeHeadingID: String?
    public var pendingScrollTarget: ScrollTarget?
    public var statusBanner: StatusBanner?

    public var backHistory: [NavigationEntry] = []
    public var forwardHistory: [NavigationEntry] = []

    public var appearance: AppearancePreferences = .default
    public var systemColorScheme: ThemeAppearance = .light
    public var livePreviewOverride: ResolvedThemeSnapshot?

    /// Latest measured width of the reader text container (clamped to columnWidth).
    public var lastReaderContentWidth: CGFloat = 720

    /// Monotonically increasing revision when a scroll target or find highlight updates.
    public var scrollRequestRevision: Int = 0
    public var findRevision: Int = 0

    public enum ScrollTarget: Equatable {
        case anchor(ReadingAnchor)
        case characterOffset(Int)
        case headingSlug(String)
        case range(NSRange)
    }

    private var loadTask: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
    private var bannerDismissTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private var currentLiveAnchor: ReadingAnchor = ReadingAnchor()

    public init(persistence: PersistenceStore = PersistenceStore(), autoLaunchRestore: Bool = true) {
        self.persistence = persistence
        let snapshot = persistence.load()
        self.libraries = snapshot.libraries
        self.selectedSidebar = snapshot.selectedSidebar
        self.currentDocumentID = snapshot.currentDocument
        self.appearance = snapshot.appearance
        self.systemColorScheme = Self.detectSystemAppearance()

        if autoLaunchRestore {
            restoreOnLaunch()
        }
    }

    public static func detectSystemAppearance() -> ThemeAppearance {
        let match = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua ? .dark : .light
    }

    // MARK: - Active Theme Resolution

    public var effectiveAppearance: ThemeAppearance {
        if let livePreviewOverride {
            return livePreviewOverride.theme.appearance
        }
        switch appearance.mode {
        case .system: return systemColorScheme
        case .light: return .light
        case .dark: return .dark
        }
    }

    public var activeThemeSnapshot: ResolvedThemeSnapshot {
        if let livePreviewOverride {
            return livePreviewOverride
        }
        return appearance.snapshot(for: effectiveAppearance)
    }

    public var activeColors: ThemePaletteColors {
        activeThemeSnapshot.colors
    }

    public var preferredSwiftUIColorScheme: ColorScheme? {
        if let livePreviewOverride {
            return livePreviewOverride.theme.appearance == .dark ? .dark : .light
        }
        switch appearance.mode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    // MARK: - Launch & Persistence

    public func restoreOnLaunch() {
        for library in libraries {
            scanLibrary(id: library.id, openRestoredDocumentIfCurrent: false)
        }
        if let currentDocumentID,
           library(for: currentDocumentID.libraryID) != nil {
            openDocument(currentDocumentID, recordHistory: false)
        } else if let libID = selectedSidebar.libraryID,
                  let lastDoc = library(for: libID)?.lastDocumentID {
            openDocument(lastDoc, recordHistory: false)
        }
    }

    public func saveImmediately() {
        persistTask?.cancel()
        let snapshot = AppStateSnapshot(
            libraries: libraries,
            selectedSidebar: selectedSidebar,
            currentDocument: currentDocumentID,
            appearance: appearance
        )
        try? persistence.save(snapshot)
    }

    private func scheduleSave() {
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.saveImmediately()
        }
    }

    // MARK: - Status Banner

    public func showBanner(_ message: String, kind: StatusBanner.Kind = .info) {
        statusBanner = StatusBanner(kind: kind, message: message)
        bannerDismissTask?.cancel()
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    public func dismissBanner() {
        bannerDismissTask?.cancel()
        statusBanner = nil
    }

    // MARK: - Library Management

    public func library(for id: UUID) -> LibraryRecord? {
        libraries.first { $0.id == id }
    }

    public func presentAddLibraryPanel() {
        let panel = NSOpenPanel()
        panel.title = "Add Library Folder"
        panel.prompt = "Add Library"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        if panel.runModal() == .OK {
            addLibraries(urls: panel.urls)
        }
    }

    public func presentReconnectPanel(for libraryID: UUID) {
        guard let lib = library(for: libraryID) else { return }
        let panel = NSOpenPanel()
        panel.title = "Reconnect “\(lib.displayName)”"
        panel.prompt = "Reconnect"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            reconnectLibrary(id: libraryID, to: url)
        }
    }

    @discardableResult
    public func addLibraries(urls: [URL]) -> [LibraryRecord] {
        var added: [LibraryRecord] = []
        for url in urls {
            if let record = addLibrary(url: url) {
                added.append(record)
            }
        }
        return added
    }

    @discardableResult
    public func addLibrary(url: URL, customName: String? = nil) -> LibraryRecord? {
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: url)
        guard LibraryFileSystem.isDirectoryAvailable(canonical) else {
            showBanner("The selected folder could not be opened.", kind: .warning)
            return nil
        }

        if let overlap = LibraryFileSystem.detectOverlap(candidateURL: canonical, existingLibraries: libraries) {
            showBanner(overlap.explanation, kind: .info)
            switch overlap {
            case .exactDuplicate(let existing):
                selectSidebar(.library(existing.id))
            case .insideExisting(let existing, let subpath):
                selectSidebar(.folder(libraryID: existing.id, relativePath: subpath))
            case .enclosesExisting(let existing):
                selectSidebar(.library(existing.id))
            }
            return nil
        }

        let bookmark = try? canonical.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let displayName = (customName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? canonical.lastPathComponent
        let record = LibraryRecord(
            displayName: displayName,
            rootPath: canonical.path,
            bookmarkData: bookmark
        )
        libraries.append(record)
        selectedSidebar = .library(record.id)
        saveImmediately()
        scanLibrary(id: record.id, openRestoredDocumentIfCurrent: false)
        return record
    }

    public func reconnectLibrary(id: UUID, to newURL: URL) {
        guard let index = libraries.firstIndex(where: { $0.id == id }) else { return }
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: newURL)
        guard LibraryFileSystem.isDirectoryAvailable(canonical) else {
            showBanner("Selected folder is unavailable.", kind: .warning)
            return
        }
        if let overlap = LibraryFileSystem.detectOverlap(
            candidateURL: canonical,
            existingLibraries: libraries,
            ignoringLibraryID: id
        ) {
            showBanner(overlap.explanation, kind: .warning)
            return
        }

        let bookmark = try? canonical.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        libraries[index].rootPath = canonical.path
        libraries[index].bookmarkData = bookmark
        offlineLibraryIDs.remove(id)
        saveImmediately()
        showBanner("Reconnected “\(libraries[index].displayName)”.", kind: .info)
        scanLibrary(id: id, openRestoredDocumentIfCurrent: true)
    }

    public func renameLibrary(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = libraries.firstIndex(where: { $0.id == id }) else { return }
        libraries[index].displayName = trimmed
        saveImmediately()
    }

    public func moveLibraries(fromOffsets source: IndexSet, toOffset destination: Int) {
        libraries.move(fromOffsets: source, toOffset: destination)
        saveImmediately()
    }

    public func moveLibrary(id: UUID, offset: Int) {
        guard let currentIndex = libraries.firstIndex(where: { $0.id == id }) else { return }
        let targetIndex = currentIndex + offset
        guard libraries.indices.contains(targetIndex) else { return }
        let item = libraries.remove(at: currentIndex)
        libraries.insert(item, at: targetIndex)
        saveImmediately()
    }

    public func removeLibrary(id: UUID) {
        guard let lib = library(for: id) else { return }
        libraries.removeAll { $0.id == id }
        documentsByLibrary[id] = nil
        folderTreesByLibrary[id] = nil
        offlineLibraryIDs.remove(id)
        scanningLibraryIDs.remove(id)
        backHistory.removeAll { $0.documentID.libraryID == id }
        forwardHistory.removeAll { $0.documentID.libraryID == id }

        if selectedSidebar.libraryID == id {
            selectedSidebar = .allLibraries
        }
        if currentDocumentID?.libraryID == id {
            clearActiveDocument()
        }
        saveImmediately()
        showBanner("Removed “\(lib.displayName)” from Neon Ink. Folder on disk was left untouched.", kind: .info)
    }

    public func refreshAllLibraries() {
        for lib in libraries {
            scanLibrary(id: lib.id, openRestoredDocumentIfCurrent: false)
        }
    }

    public func scanLibrary(id: UUID, openRestoredDocumentIfCurrent: Bool = false) {
        guard let lib = library(for: id) else { return }
        scanningLibraryIDs.insert(id)
        Task { [weak self] in
            let scanResult = await Task.detached(priority: .userInitiated) {
                LibraryFileSystem.scanLibrary(lib)
            }.value
            guard let self, self.library(for: id)?.rootPath == lib.rootPath else { return }
            self.scanningLibraryIDs.remove(id)

            switch scanResult {
            case .success(let items):
                self.offlineLibraryIDs.remove(id)
                self.documentsByLibrary[id] = items
                self.folderTreesByLibrary[id] = LibraryFileSystem.buildFolderTree(for: id, from: items)
                if openRestoredDocumentIfCurrent,
                   let current = self.currentDocumentID,
                   current.libraryID == id {
                    self.openDocument(current, recordHistory: false)
                }
            case .failure(let error):
                if error != .cancelled {
                    self.offlineLibraryIDs.insert(id)
                    self.documentsByLibrary[id] = []
                    self.folderTreesByLibrary[id] = []
                }
            }
        }
    }

    // MARK: - Document Listing & Selection

    public var visibleDocuments: [DocumentItem] {
        let baseItems: [DocumentItem]
        switch selectedSidebar {
        case .allLibraries:
            baseItems = libraries.flatMap { documentsByLibrary[$0.id] ?? [] }
        case .library(let libID):
            baseItems = documentsByLibrary[libID] ?? []
        case .folder(let libID, let relPath):
            let prefix = relPath + "/"
            baseItems = (documentsByLibrary[libID] ?? []).filter { item in
                item.directoryPath == relPath || item.directoryPath.hasPrefix(prefix)
            }
        }

        let trimmedFilter = listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedFilter.isEmpty else { return baseItems }
        return baseItems.filter { item in
            item.fileName.lowercased().contains(trimmedFilter) ||
                item.relativePath.lowercased().contains(trimmedFilter) ||
                (library(for: item.libraryID)?.displayName.lowercased().contains(trimmedFilter) ?? false)
        }
    }

    public var duplicateFileNamesInVisibleList: Set<String> {
        var counts: [String: Int] = [:]
        for item in visibleDocuments {
            counts[item.fileName.lowercased(), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    public func selectSidebar(_ selection: SidebarSelection) {
        let previousLibraryID = selectedSidebar.libraryID
        selectedSidebar = selection

        // When switching libraries, restore that library's independent last document & reading position!
        if case .library(let libID) = selection, libID != previousLibraryID {
            if let lastDoc = library(for: libID)?.lastDocumentID {
                if currentDocumentID != lastDoc {
                    openDocument(lastDoc, recordHistory: true)
                }
            } else if currentDocumentID?.libraryID != libID {
                clearActiveDocument()
            }
        }
        scheduleSave()
    }

    public func clearActiveDocument() {
        loadTask?.cancel()
        renderTask?.cancel()
        currentDocumentID = nil
        loadedDocument = nil
        renderedDocument = nil
        activeHeadingID = nil
        presentationState.reset()
        clearFindMatches()
        scheduleSave()
    }

    public func openDocument(
        _ docID: DocumentID,
        recordHistory: Bool = true,
        targetAnchor: ReadingAnchor? = nil,
        targetSlug: String? = nil
    ) {
        guard let libIndex = libraries.firstIndex(where: { $0.id == docID.libraryID }) else { return }

        // Save current anchor before switching away
        if let existing = currentDocumentID {
            persistCurrentAnchor(for: existing)
        }

        if recordHistory, let old = currentDocumentID, old != docID {
            backHistory.append(NavigationEntry(documentID: old, anchor: currentLiveAnchor))
            forwardHistory.removeAll()
        }

        loadTask?.cancel()
        renderTask?.cancel()

        currentDocumentID = docID
        libraries[libIndex].lastDocumentPath = docID.relativePath
        presentationState.reset()
        clearFindMatches()

        // Ensure sidebar scope doesn't hide the opened document if user is in another single library
        if case .library(let scopedID) = selectedSidebar, scopedID != docID.libraryID {
            selectedSidebar = .library(docID.libraryID)
        } else if case .folder(let scopedID, let folderPath) = selectedSidebar {
            if scopedID != docID.libraryID || (!docID.directoryPath.hasPrefix(folderPath) && docID.directoryPath != folderPath) {
                selectedSidebar = .library(docID.libraryID)
            }
        }

        let library = libraries[libIndex]
        let savedAnchor = targetAnchor ?? library.readingPositions[docID.relativePath]
        if let targetSlug, !targetSlug.isEmpty {
            pendingScrollTarget = .headingSlug(targetSlug)
        } else if let savedAnchor {
            pendingScrollTarget = .anchor(savedAnchor)
        } else {
            pendingScrollTarget = .characterOffset(0)
        }
        currentLiveAnchor = savedAnchor ?? ReadingAnchor()

        isLoadingDocument = true
        loadedDocument = nil
        renderedDocument = nil
        activeHeadingID = nil
        saveImmediately()

        let snapshot = activeThemeSnapshot
        let width = effectiveRenderWidth

        loadTask = Task { [weak self] in
            let loadResult: Result<LoadedDocument, Error> = await Task.detached(priority: .userInitiated) {
                Result { try DocumentLoader.load(documentID: docID, in: library) }
            }.value

            guard !Task.isCancelled, let self, self.currentDocumentID == docID else { return }
            self.isLoadingDocument = false

            switch loadResult {
            case .failure(let error):
                self.showBanner("Could not open \(docID.fileName): \(error.localizedDescription)", kind: .warning)
                self.loadedDocument = nil
                self.renderedDocument = nil
            case .success(let loaded):
                self.loadedDocument = loaded
                self.presentationState.applyLoadedDocument(loaded)
                if loaded.canRenderRichMarkdown, let ast = loaded.parsedDocument {
                    self.startRender(document: ast, outline: loaded.outline, snapshot: snapshot, width: width)
                } else {
                    self.renderedDocument = nil
                    self.scrollRequestRevision += 1
                    if self.isFindPresented && !self.findQuery.isEmpty {
                        self.recomputeFindMatches()
                    }
                }
            }
        }
    }

    public var effectiveRenderWidth: CGFloat {
        min(max(320, lastReaderContentWidth), CGFloat(activeThemeSnapshot.typography.columnWidth))
    }

    public func reRenderPreservingAnchor(contentWidth: CGFloat? = nil) {
        if let contentWidth, contentWidth > 100 {
            lastReaderContentWidth = contentWidth
        }
        guard let loaded = loadedDocument, loaded.canRenderRichMarkdown, let ast = loaded.parsedDocument else {
            return
        }
        // Preserve current reading anchor across theme / typography / width changes!
        pendingScrollTarget = .anchor(currentLiveAnchor)
        startRender(
            document: ast,
            outline: loaded.outline,
            snapshot: activeThemeSnapshot,
            width: effectiveRenderWidth
        )
    }

    private func startRender(
        document: DocumentNode,
        outline: [OutlineHeading],
        snapshot: ResolvedThemeSnapshot,
        width: CGFloat
    ) {
        renderTask?.cancel()
        isRenderingDocument = true
        renderTask = Task { [weak self] in
            let rendered = await Task.detached(priority: .userInitiated) {
                await MarkdownDocumentRenderer.render(
                    document: document,
                    outline: outline,
                    snapshot: snapshot,
                    contentWidth: width
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.renderedDocument = rendered
            self.isRenderingDocument = false
            self.scrollRequestRevision += 1
            if self.isFindPresented && !self.findQuery.isEmpty {
                self.recomputeFindMatches()
            }
        }
    }

    // MARK: - Reading Anchor & Outline

    public func reportReadingPosition(characterOffset: Int, scrollFraction: Double) {
        guard let docID = currentDocumentID, !showSourceView else { return }
        if let rendered = renderedDocument {
            let anchor = rendered.makeReadingAnchor(atCharacterOffset: characterOffset, scrollFraction: scrollFraction)
            currentLiveAnchor = anchor
            activeHeadingID = rendered.activeHeading(atCharacterOffset: characterOffset)?.id
            persistCurrentAnchor(for: docID)
        } else {
            currentLiveAnchor = ReadingAnchor(characterOffset: characterOffset, scrollFraction: scrollFraction)
            persistCurrentAnchor(for: docID)
        }
    }

    private func persistCurrentAnchor(for docID: DocumentID) {
        guard let idx = libraries.firstIndex(where: { $0.id == docID.libraryID }) else { return }
        if libraries[idx].readingPositions[docID.relativePath] != currentLiveAnchor {
            libraries[idx].readingPositions[docID.relativePath] = currentLiveAnchor
            scheduleSave()
        }
    }

    @discardableResult
    public func toggleSourceView() -> Bool {
        let changed = presentationState.toggleSourceView(for: loadedDocument)
        if changed, isFindPresented {
            recomputeFindMatches()
        }
        return changed
    }

    @discardableResult
    public func setShowSourceView(_ showSource: Bool) -> Bool {
        let previous = showSourceView
        let accepted = presentationState.setShowSourceView(showSource, for: loadedDocument)
        if showSourceView != previous, isFindPresented {
            recomputeFindMatches()
        }
        return accepted
    }

    public func jumpToHeading(_ heading: OutlineHeading) {
        guard loadedDocument?.canRenderRichMarkdown == true else { return }
        if showSourceView {
            _ = setShowSourceView(false)
        }
        pendingScrollTarget = .headingSlug(heading.slug)
        activeHeadingID = heading.id
        scrollRequestRevision += 1
    }

    // MARK: - Links & History Navigation

    public func handleLinkTap(rawHref: String) {
        guard let docID = currentDocumentID, let lib = library(for: docID.libraryID) else { return }
        let resolved = LibraryFileSystem.resolveLink(href: rawHref, from: docID, in: lib)
        switch resolved {
        case .internalAnchor(let fragment):
            if let rendered = renderedDocument, let heading = rendered.heading(forSlug: fragment) {
                jumpToHeading(heading.outline)
            } else {
                showBanner("Heading “#\(fragment)” was not found in this document.", kind: .warning)
            }
        case .libraryDocument(let targetID, let fragment):
            openDocument(targetID, recordHistory: true, targetSlug: fragment)
        case .external(let url):
            NSWorkspace.shared.open(url)
        case .missing(let path):
            showBanner("Linked file not found in library: \(path)", kind: .warning)
        case .blocked(let reason):
            showBanner(reason, kind: .warning)
        }
    }

    public var canGoBack: Bool { !backHistory.isEmpty }
    public var canGoForward: Bool { !forwardHistory.isEmpty }

    public func goBack() {
        guard let target = backHistory.popLast() else { return }
        if let current = currentDocumentID {
            forwardHistory.append(NavigationEntry(documentID: current, anchor: currentLiveAnchor))
        }
        openDocument(target.documentID, recordHistory: false, targetAnchor: target.anchor)
    }

    public func goForward() {
        guard let target = forwardHistory.popLast() else { return }
        if let current = currentDocumentID {
            backHistory.append(NavigationEntry(documentID: current, anchor: currentLiveAnchor))
        }
        openDocument(target.documentID, recordHistory: false, targetAnchor: target.anchor)
    }

    public func selectAdjacentDocument(offset: Int) {
        let docs = visibleDocuments
        guard !docs.isEmpty else { return }
        guard let currentDocumentID,
              let idx = docs.firstIndex(where: { $0.id == currentDocumentID }) else {
            if let first = docs.first {
                openDocument(first.id)
            }
            return
        }
        let nextIdx = idx + offset
        guard docs.indices.contains(nextIdx) else { return }
        openDocument(docs[nextIdx].id)
    }

    // MARK: - Find in Document

    public func openFind() {
        isFindPresented = true
        recomputeFindMatches()
    }

    public func closeFind() {
        isFindPresented = false
        clearFindMatches()
    }

    public func clearFindMatches() {
        findMatches = []
        currentFindMatchIndex = 0
        findRevision += 1
    }

    public func updateFindQuery(_ query: String) {
        findQuery = query
        recomputeFindMatches()
    }

    public func toggleFindCaseSensitive() {
        findCaseSensitive.toggle()
        recomputeFindMatches()
    }

    public func recomputeFindMatches() {
        let needle = findQuery
        guard !needle.isEmpty else {
            clearFindMatches()
            return
        }

        let haystack: NSString
        if presentationMode == .richMarkdown, let rendered = renderedDocument {
            haystack = rendered.attributedString.string as NSString
        } else if let loaded = loadedDocument {
            haystack = loaded.sourceText as NSString
        } else {
            clearFindMatches()
            return
        }

        let options: NSString.CompareOptions = findCaseSensitive ? [] : [.caseInsensitive, .diacriticInsensitive]
        var matches: [NSRange] = []
        var searchRange = NSRange(location: 0, length: haystack.length)
        while searchRange.location < haystack.length {
            let found = haystack.range(of: needle, options: options, range: searchRange)
            if found.location == NSNotFound || found.length == 0 {
                break
            }
            matches.append(found)
            let nextLoc = found.location + found.length
            searchRange = NSRange(location: nextLoc, length: haystack.length - nextLoc)
        }

        findMatches = matches
        currentFindMatchIndex = 0
        findRevision += 1

        if let first = matches.first {
            pendingScrollTarget = .range(first)
            scrollRequestRevision += 1
        }
    }

    public func nextFindMatch() {
        guard !findMatches.isEmpty else { return }
        currentFindMatchIndex = (currentFindMatchIndex + 1) % findMatches.count
        findRevision += 1
        pendingScrollTarget = .range(findMatches[currentFindMatchIndex])
        scrollRequestRevision += 1
    }

    public func previousFindMatch() {
        guard !findMatches.isEmpty else { return }
        currentFindMatchIndex = (currentFindMatchIndex - 1 + findMatches.count) % findMatches.count
        findRevision += 1
        pendingScrollTarget = .range(findMatches[currentFindMatchIndex])
        scrollRequestRevision += 1
    }

    // MARK: - Appearance & Theme Actions

    public func updateSystemColorScheme(_ scheme: ThemeAppearance) {
        guard systemColorScheme != scheme else { return }
        systemColorScheme = scheme
        if appearance.mode == .system && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    public func setAppearanceMode(_ mode: AppearanceMode) {
        guard appearance.mode != mode else { return }
        appearance.mode = mode
        saveImmediately()
        reRenderPreservingAnchor()
    }

    public func selectTheme(id: String, for targetAppearance: ThemeAppearance) {
        switch targetAppearance {
        case .light:
            appearance.selectedLightThemeID = id
        case .dark:
            appearance.selectedDarkThemeID = id
        }
        saveImmediately()
        if effectiveAppearance == targetAppearance && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    public func setExtendedPalette(_ enabled: Bool, for targetAppearance: ThemeAppearance) {
        switch targetAppearance {
        case .light:
            appearance.useExtendedLightPalette = enabled
        case .dark:
            appearance.useExtendedDarkPalette = enabled
        }
        saveImmediately()
        if effectiveAppearance == targetAppearance && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    public func updateTypography(_ update: (inout ReadingTypographySettings) -> Void) {
        var next = appearance.typography
        update(&next)
        guard next != appearance.typography else { return }
        appearance.typography = next
        saveImmediately()
        reRenderPreservingAnchor()
    }

    public func saveCustomTheme(_ theme: ThemeDefinition, selectImmediately: Bool = true) {
        var custom = theme
        custom.group = .custom
        if let idx = appearance.customThemes.firstIndex(where: { $0.id == custom.id }) {
            appearance.customThemes[idx] = custom
        } else {
            appearance.customThemes.append(custom)
        }
        if selectImmediately {
            switch custom.appearance {
            case .light:
                appearance.selectedLightThemeID = custom.id
            case .dark:
                appearance.selectedDarkThemeID = custom.id
            }
        }
        saveImmediately()
        if effectiveAppearance == custom.appearance && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    public func duplicateTheme(_ source: ThemeDefinition) -> ThemeDefinition {
        let existingNames = ThemeCatalog.themes(for: source.appearance, customThemes: appearance.customThemes).map(\.name)
        let newName = ThemeCatalog.uniqueCustomName(basedOn: source.name, existingNames: existingNames)
        let copy = ThemeDefinition(
            id: "custom-\(UUID().uuidString.lowercased())",
            name: newName,
            appearance: source.appearance,
            group: .custom,
            basePaletteID: source.isBuiltIn ? source.id : source.basePaletteID,
            overrides: source.overrides
        )
        saveCustomTheme(copy, selectImmediately: false)
        return copy
    }

    public func deleteCustomTheme(id: String) {
        guard let target = appearance.customThemes.first(where: { $0.id == id }) else { return }
        appearance.customThemes.removeAll { $0.id == id }
        if appearance.selectedLightThemeID == id {
            appearance.selectedLightThemeID = ThemeCatalog.defaultThemeID(for: .light)
        }
        if appearance.selectedDarkThemeID == id {
            appearance.selectedDarkThemeID = ThemeCatalog.defaultThemeID(for: .dark)
        }
        saveImmediately()
        if effectiveAppearance == target.appearance {
            reRenderPreservingAnchor()
        }
    }

    public func resetAppearanceToDefaultPair() {
        appearance.resetToDefaultPair()
        livePreviewOverride = nil
        saveImmediately()
        reRenderPreservingAnchor()
        showBanner("Restored default theme pair (Paper / Midnight, System).", kind: .info)
    }

    public func beginLivePreview(theme: ThemeDefinition, useExtendedPalette: Bool) {
        let colors = ThemeCatalog.resolveColors(for: theme)
        livePreviewOverride = ResolvedThemeSnapshot(
            theme: theme,
            colors: colors,
            useExtendedPalette: useExtendedPalette,
            typography: appearance.typography
        )
        reRenderPreservingAnchor()
    }

    public func endLivePreview() {
        guard livePreviewOverride != nil else { return }
        livePreviewOverride = nil
        reRenderPreservingAnchor()
    }
}
