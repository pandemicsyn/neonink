import AppKit
import NeonInkCore

struct FieldNotesTour: Equatable {
    enum Step { case find, ask, finished }

    struct Origin: Equatable {
        let libraryID: UUID
        let root: LibraryRootIdentity?
        var sidebar: SidebarSelection
        let pane: WorkspaceMiddlePane
        var entry: NavigationEntry?
    }

    let sampleID: UUID
    var origin: Origin
    var homeID: UUID { origin.libraryID }
    var step: Step = .find

    static let auroraPath = "Iceland/Aurora.md"
    static let planPath = "Iceland/Shoot-Plan.md"
    static let watchPath = "Night-Watch.html"

    static func canOpen(_ path: String, in root: URL, directory: Bool = false) -> Bool {
        // Match FieldNotesSeed's workspace aliases without following links inside a library.
        var file = root.appending(path: path).path
        if ["/var/", "/tmp/", "/etc/"].contains(where: file.hasPrefix) { file = "/private" + file }
        let fd = open(file, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG)
    }

    var aurora: DocumentID { DocumentID(libraryID: sampleID, relativePath: Self.auroraPath) }
    var plan: DocumentID { DocumentID(libraryID: sampleID, relativePath: Self.planPath) }
    var watch: DocumentID { DocumentID(libraryID: sampleID, relativePath: Self.watchPath) }
}

extension AppStore {
    var personalLibraries: [LibraryRecord] { libraries.filter { !$0.isSample } }
    var sampleLibrary: LibraryRecord? { libraries.first(where: \.isSample) }

    /// An explicit visit to the sample is the only place it participates in
    /// navigation. Keep the user's own library as the default everywhere else.
    var browsingLibraries: [LibraryRecord] {
        if let id = documentScope.libraryID, let library = library(for: id), library.isSample { return [library] }
        return personalLibraries
    }

    @discardableResult
    func addChosenLibrary(url: URL) -> LibraryRecord? {
        guard welcomeFlow.setupLibraryID == nil else { return nil }
        return addLibrary(url: url, customName: nil, offerSetup: true, captureIdentity: LibraryRootIdentity.capture(at:))
    }

    func presentNewLibraryPanel() {
        let panel = NSSavePanel()
        panel.title = "New Library"
        panel.nameFieldLabel = "Folder name:"
        panel.nameFieldStringValue = "My Notes"
        panel.prompt = "Create Library"
        panel.message = "Choose where to keep your new folder of notes."
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { createFirstLibrary(at: url) }
    }

    func createFirstLibrary(at url: URL) {
        if let workspaceError {
            showBanner(workspaceError.localizedDescription, kind: .warning)
            return
        }
        guard libraries.isEmpty, !welcomeFlow.isComplete else { return }
        do {
            // Even if a save panel offers Replace, never take over an existing file or folder.
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            addChosenLibrary(url: url)
        } catch {
            showBanner("Couldn’t create that folder. Try another name or location.", kind: .warning)
        }
    }

    func changeFirstLibrary(_ id: UUID) {
        guard welcomeFlow.setupLibraryID == id, libraries.count == 1 else { return }
        removeLibrary(id: id)
        guard libraries.isEmpty else { return }
        welcomeFlow.chooseAgain()
        saveImmediately()
    }

    func finishWritingSetup(includeSample: Bool) {
        guard let id = welcomeFlow.setupLibraryID else { return }
        welcomeFlow.setupLibraryID = nil
        if includeSample { startFieldNotesTour(returningTo: id) }
    }

    func startFieldNotesTour(returningTo preferredID: UUID? = nil, freshCopy: Bool = false) {
        let personal = personalLibraries
        let replay = welcomeFlow.tour
        let recent = backHistory.last { entry in personal.contains { $0.id == entry.documentID.libraryID } }
        let candidates = [preferredID, replay?.homeID, currentDocumentID?.libraryID, selectedSidebar.libraryID, recent?.documentID.libraryID]
        let desired = candidates.lazy.compactMap { id in personal.first { $0.id == id } }.first
        let previous = sampleLibrary
        guard !welcomeFlow.isPreparingSample, welcomeFlow.setupLibraryID == nil, !freshCopy || previous == nil,
              let home = desired ?? personal.first else { return }
        guard canSwitchTourDocument else { return }
        welcomeFlow.sampleRecovery = nil
        let copy = freshCopy ? UUID() : welcomeFlow.sampleCopy
        let state = copy.map { persistence.fileURL.appendingPathExtension($0.uuidString) } ?? persistence.fileURL
        let selection = selectedSidebar
        let document = currentDocumentID
        let pane = middlePane
        welcomeFlow.isPreparingSample = true
        welcomeFlow.preparation = Task { [weak self] in
            defer {
                self?.welcomeFlow.isPreparingSample = false
                self?.welcomeFlow.preparation = nil
            }
            let prepared = await Task.detached(priority: .userInitiated) {
                try FieldNotesSeed.prepare(stateURL: state, excluding: personal, allowCreate: previous == nil)
            }.result
            // Never pull someone away from another note or a newly chosen folder.
            guard let self, !Task.isCancelled, selectedSidebar == selection, currentDocumentID == document,
                  middlePane == pane, welcomeFlow.tour == replay, sampleLibrary?.id == previous?.id,
                  personalLibraries.map(\.id) == personal.map(\.id), library(for: home.id)?.rootIdentity == home.rootIdentity, !hasPendingReaderOpen, canSwitchTourDocument else { return }
            if case .failure(FieldNotesSeed.Failure.overlap) = prepared {
                showBanner("Field Notes needs a separate folder outside your library. Your notes are unchanged.", kind: .warning)
                return
            }
            guard let root = try? prepared.get(), let identity = LibraryRootIdentity.capture(at: root) else {
                let container = FieldNotesSeed.root(for: state).deletingLastPathComponent()
                if previous != nil || FileManager.default.fileExists(atPath: container.path) {
                    welcomeFlow.sampleRecovery = container
                } else {
                    showBanner("Couldn’t open Field Notes. You can try again in Help → Getting Started.", kind: .warning)
                }
                return
            }
            guard [FieldNotesTour.auroraPath, FieldNotesTour.planPath, FieldNotesTour.watchPath].allSatisfy({
                FieldNotesTour.canOpen($0, in: root)
            }) else {
                welcomeFlow.sampleRecovery = root.deletingLastPathComponent()
                return
            }
            let useSelection = preferredID != home.id && (selection.libraryID == nil || selection.libraryID != previous?.id)
            var entry = document.flatMap { $0.libraryID == home.id ? navigationEntry($0) : nil }
            entry?.mode = currentMarkdownMode
            if entry == nil, let previous, document?.libraryID == previous.id {
                entry = backHistory.last { $0.documentID.libraryID == home.id }
            }
            let previousOrigin = replay?.homeID == home.id ? replay?.origin : nil
            let origin = previousOrigin ?? FieldNotesTour.Origin(
                libraryID: home.id, root: home.rootIdentity, sidebar: useSelection ? selection : .library(home.id),
                pane: useSelection ? pane : .documents, entry: entry
            )
            let sample: LibraryRecord
            if let existing = sampleLibrary {
                guard existing.rootIdentity?.matches(identity) == true,
                      existing.rootURL.standardizedFileURL.path == root.resolvingSymlinksInPath().path,
                      !offlineLibraryIDs.contains(existing.id) else {
                    welcomeFlow.sampleRecovery = root.deletingLastPathComponent()
                    return
                }
                sample = existing
            } else {
                let previousCopy = welcomeFlow.sampleCopy
                welcomeFlow.sampleCopy = copy
                guard let added = addLibrary(url: root, customName: "Field Notes", sample: true, captureIdentity: { url in
                    guard let live = LibraryRootIdentity.capture(at: url), live.matches(identity) else { return nil }
                    return live
                }) else {
                    welcomeFlow.sampleCopy = previousCopy
                    return
                }
                sample = added
            }
            let tour = FieldNotesTour(sampleID: sample.id, origin: origin)
            listFilterQuery = ""
            middlePane = .documents
            selectedSidebar = .library(sample.id)
            welcomeFlow.tour = tour
            openTourNote(tour.aurora)
            saveImmediately()
        }
    }

    private var canSwitchTourDocument: Bool {
        guard !sourceEditor.hasUnpersistedBuffer, !sourceEditor.session.hasUnsavedChanges,
              sourceEditor.session.conflict == nil, noteDrafts.active == nil, newNoteTitle == nil else {
            showBanner("Finish your current edit, then try again.", kind: .warning)
            return false
        }
        return true
    }

    func openTourNote(_ id: DocumentID) {
        guard let tour = welcomeFlow.tour, tour.sampleID == id.libraryID, canSwitchTourDocument else { return }
        openDocument(id, navigation: NavigationEntry(documentID: id, anchor: nil, mode: .read))
    }

    func openTourSource(_ id: DocumentID) {
        guard let tour = welcomeFlow.tour, id == tour.plan || id == tour.watch else { return }
        showsSampleQuestion = false
        guard canSwitchTourDocument, let sample = sampleLibrary else { return }
        guard FieldNotesTour.canOpen(id.relativePath, in: sample.rootURL) else {
            welcomeFlow.sampleRecovery = sample.rootURL.deletingLastPathComponent()
            return
        }
        startDocumentOpen(DocumentOpenRequest(id: id, targetSlug: id == tour.plan ? "compare-the-frames" : nil,
                                              navigation: NavigationEntry(documentID: id, anchor: nil, mode: .read)), tourSource: true)
    }

    func leaveFieldNotesTour() {
        if let tour = welcomeFlow.tour { history.removeLibrary(tour.sampleID) }
        if welcomeFlow.tour?.step == .find { isQuickOpenPresented = false }
        showsSampleQuestion = false
        welcomeFlow.tour = nil
    }

    func finishFieldNotesTour() {
        guard let tour = welcomeFlow.tour, canSwitchTourDocument else { return }
        leaveFieldNotesTour()
        restoreTourOrigin(tour.origin)
    }

    /// Resolve against the proposed registry and collections, including removals
    /// that have not yet been committed to the live workspace.
    func tourDestination(_ origin: FieldNotesTour.Origin, libraries: [LibraryRecord], collections: [SavedSearch])
        -> (sidebar: SidebarSelection, document: DocumentID?) {
        guard let home = libraries.first(where: { $0.id == origin.libraryID && !$0.isSample }),
              let root = origin.root, home.rootIdentity == root,
              let live = LibraryRootIdentity.capture(at: home.rootURL), root.matches(live) else {
            return (.allLibraries, nil)
        }
        var sidebar = origin.sidebar
        if case .collection(let id) = sidebar, !collections.contains(where: { $0.id == id }) {
            sidebar = .allLibraries
        } else if let id = sidebar.libraryID {
            if let library = libraries.first(where: { $0.id == id && !$0.isSample }) {
                if let path = sidebar.folderPath,
                   offlineLibraryIDs.contains(id) || LibraryFileSystem.isPathExcluded(relativePath: path, exclusions: library.exclusions, isDirectory: true)
                   || !FieldNotesTour.canOpen(path, in: library.rootURL, directory: true) {
                    sidebar = .library(id)
                }
            } else {
                sidebar = .allLibraries
            }
        }
        guard let id = origin.entry?.documentID ?? home.lastDocumentID, id.libraryID == home.id,
              !LibraryFileSystem.isPathExcluded(relativePath: id.relativePath, exclusions: home.exclusions),
              FieldNotesTour.canOpen(id.relativePath, in: home.rootURL) else { return (sidebar, nil) }
        return (sidebar, id)
    }

    func restoreTourOrigin(_ origin: FieldNotesTour.Origin) {
        cancelPendingOpen()
        let destination = tourDestination(origin, libraries: libraries, collections: savedSearches)
        selectedSidebar = destination.sidebar
        middlePane = origin.pane
        if let entry = origin.entry { history.discardReturn(to: entry.documentID) }
        // A failed or cancelled preflight must not leave the sample in a personal library.
        if let id = currentDocumentID, library(for: id.libraryID)?.isSample == true {
            clearActiveDocument()
        }
        if destination.document == nil, let index = libraries.firstIndex(where: { $0.id == origin.libraryID && $0.rootIdentity == origin.root }),
           destination.sidebar.libraryID == origin.libraryID, libraries[index].lastDocumentID == origin.entry?.documentID {
            libraries[index].lastDocumentPath = nil
        }
        if let id = destination.document, currentDocumentID != id {
            openDocument(id, recordHistory: false, targetAnchor: origin.entry?.anchor, keepMiddlePane: true, navigation: origin.entry)
        }
        scheduleSave()
    }
}
