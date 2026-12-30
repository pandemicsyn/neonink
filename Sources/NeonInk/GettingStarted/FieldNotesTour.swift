import AppKit
import NeonInkCore

struct FieldNotesTour: Equatable {
    enum Step { case find, ask, finished }

    let sampleID: UUID
    let homeID: UUID
    var step: Step = .find

    var aurora: DocumentID { DocumentID(libraryID: sampleID, relativePath: "Iceland/Aurora.md") }
    var plan: DocumentID { DocumentID(libraryID: sampleID, relativePath: "Iceland/Shoot-Plan.md") }
    var watch: DocumentID { DocumentID(libraryID: sampleID, relativePath: "Night-Watch.html") }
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
        guard libraries.isEmpty, !welcomeFlow.isComplete, workspaceError == nil else { return }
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
        let desired = preferredID ?? welcomeFlow.tour?.homeID ?? selectedSidebar.libraryID
        let previous = sampleLibrary
        guard !welcomeFlow.isPreparingSample, welcomeFlow.setupLibraryID == nil, !freshCopy || previous == nil,
              let home = personal.first(where: { $0.id == desired }) ?? personal.first else { return }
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
                  middlePane == pane, sampleLibrary?.id == previous?.id, personalLibraries.map(\.id) == personal.map(\.id) else { return }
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
            let tour = FieldNotesTour(sampleID: sample.id, homeID: home.id)
            guard [tour.aurora, tour.plan, tour.watch].allSatisfy({ id in
                (try? root.appending(path: id.relativePath).resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            }) else {
                leaveFieldNotesTour()
                selectSidebar(.library(home.id))
                showBanner("Some tour notes are missing. Your edits to Field Notes are still here.", kind: .warning)
                return
            }
            listFilterQuery = ""
            selectSidebar(.library(sample.id))
            welcomeFlow.tour = tour
            openTourNote(tour.aurora)
            saveImmediately()
        }
    }

    func openTourNote(_ id: DocumentID) {
        guard let tour = welcomeFlow.tour, tour.sampleID == id.libraryID else { return }
        openDocument(id, recordHistory: false, navigation: NavigationEntry(documentID: id, anchor: nil, mode: .read))
    }

    func openTourSource(_ id: DocumentID) {
        guard let tour = welcomeFlow.tour, id == tour.plan || id == tour.watch else { return }
        showsSampleQuestion = false
        welcomeFlow.tour?.step = .finished
        if id == tour.plan {
            openDocument(id, recordHistory: false, targetSlug: "compare-the-frames")
        } else {
            openTourNote(id)
        }
    }

    func leaveFieldNotesTour() {
        if welcomeFlow.tour?.step == .find { isQuickOpenPresented = false }
        showsSampleQuestion = false
        welcomeFlow.tour = nil
    }

    func finishFieldNotesTour() {
        guard let tour = welcomeFlow.tour else { return }
        leaveFieldNotesTour()
        selectSidebar(library(for: tour.homeID) == nil ? .allLibraries : .library(tour.homeID))
    }
}
