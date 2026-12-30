import Accessibility
import AppKit
import NeonInkCore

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
        guard welcomeFlow.setupLibraryID != nil else { return }
        welcomeFlow.setupLibraryID = nil
        if includeSample { addFieldNotes() }
    }

    func addFieldNotes(freshCopy: Bool = false) {
        let personal = personalLibraries
        guard !personal.isEmpty, sampleLibrary == nil, !welcomeFlow.isPreparingSample, welcomeFlow.setupLibraryID == nil else { return }
        welcomeFlow.sampleRecovery = nil
        let copy = freshCopy ? UUID() : welcomeFlow.sampleCopy
        let state = copy.map { persistence.fileURL.appendingPathExtension($0.uuidString) } ?? persistence.fileURL
        welcomeFlow.isPreparingSample = true
        welcomeFlow.preparation = Task { [weak self] in
            defer {
                self?.welcomeFlow.isPreparingSample = false
                self?.welcomeFlow.preparation = nil
            }
            let prepared = await Task.detached(priority: .userInitiated) {
                try FieldNotesSeed.prepare(stateURL: state, excluding: personal)
            }.result
            // The user can rearrange their libraries while the copy is prepared.
            // addLibrary checks the folder against the current roots before registering it.
            guard let self, !Task.isCancelled, sampleLibrary == nil, !personalLibraries.isEmpty else { return }
            if case .failure(FieldNotesSeed.Failure.overlap) = prepared {
                showBanner("Field Notes needs a separate folder outside your library. Your notes are unchanged.", kind: .warning)
                return
            }
            guard let root = try? prepared.get(), let identity = LibraryRootIdentity.capture(at: root) else {
                let container = FieldNotesSeed.root(for: state).deletingLastPathComponent()
                if FileManager.default.fileExists(atPath: container.path) {
                    welcomeFlow.sampleRecovery = container
                } else {
                    showBanner("Couldn’t open Field Notes. You can try again in Help → Getting Started.", kind: .warning)
                }
                return
            }
            let previousCopy = welcomeFlow.sampleCopy
            welcomeFlow.sampleCopy = copy
            guard addLibrary(url: root, customName: "Field Notes", sample: true, captureIdentity: { url in
                guard let live = LibraryRootIdentity.capture(at: url), live.matches(identity) else { return nil }
                return live
            }) != nil else {
                welcomeFlow.sampleCopy = previousCopy
                return
            }
            let message = "Field Notes is in your sidebar."
            if statusBanner?.kind != .warning, statusBanner?.action == nil { showBanner(message) }
            AccessibilityNotification.Announcement(message).post()
        }
    }
}
