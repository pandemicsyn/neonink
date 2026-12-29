import AppKit
import CryptoKit
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import Observation
import UniformTypeIdentifiers

@MainActor
final class FileOpenQueue {
    private var pending: ArraySlice<URL> = []
    private var queuedLinks = 0
    private var handler: ((URL) async -> Void)?
    private var draining = false
    /// Finishes once the queue is empty or waiting for an import or quit.
    private(set) var drainTask: Task<Void, Never>?

    private var isReady: () -> Bool = { true }

    func install(whenReady ready: @escaping () -> Bool = { true }, _ handler: @escaping (URL) async -> Void) {
        isReady = ready
        self.handler = handler
        drain()
    }

    func enqueue(_ urls: [URL]) {
        for url in urls {
            if !url.isFileURL {
                // Limit requests from external links without dropping a Finder selection.
                guard url.scheme?.lowercased() == "neonink", queuedLinks < 32 else { continue }
                queuedLinks += 1
            }
            pending.append(url)
        }
        drain()
    }

    private func drain() {
        guard let handler, !draining, !pending.isEmpty else { return }
        draining = true
        drainTask = Task {
            while !pending.isEmpty {
                // Keep the head of the queue during an import or a deferred quit.
                // Retest on the next actor turn, after the change is committed.
                if !isReady() {
                    withObservationTracking {
                        _ = isReady()
                    } onChange: { [weak queue = self] in
                        Task { @MainActor in
                            queue?.draining = false
                            queue?.drain()
                        }
                    }
                    return
                }
                let url = pending.removeFirst()
                if !url.isFileURL { queuedLinks -= 1 }
                await handler(url)
            }
            pending = []
            draining = false
        }
    }
}

struct MarkdownTarget: Sendable {
    let url: URL
    let scope: LibraryRecord
    let id: DocumentID
    let connected: Bool

    static func resolve(_ input: URL, libraries: [LibraryRecord]) throws -> Self {
        guard input.isFileURL, ["", "localhost"].contains(input.host ?? ""),
              input.query == nil, input.fragment == nil, !input.path.utf8.contains(0),
              let path = realpath(input.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { free(path) }
        let url = URL(fileURLWithPath: String(cString: path))
        guard DocumentFormat.from(fileExtension: url.pathExtension) == .markdown,
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let matches = libraries.compactMap { library -> Self? in
            guard let relative = LibraryFileSystem.relativePath(from: library.rootURL, to: url),
                  !LibraryFileSystem.isPathExcluded(relativePath: relative, exclusions: library.exclusions) else { return nil }
            return Self(url: url, scope: library, id: DocumentID(libraryID: library.id, relativePath: relative), connected: true)
        }
        guard matches.count <= 1 else {
            throw FileOpenError("This file belongs to more than one library. Choose the library in the sidebar.")
        }
        if let match = matches.first { return match }

        return try standalone(url)
    }

    static func standaloneID(for url: URL) -> DocumentID {
        let key = SHA256.hash(data: Data(url.path.utf8)).withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        return DocumentID(libraryID: UUID(uuid: key), relativePath: url.lastPathComponent)
    }

    static func standalone(_ url: URL) throws -> Self {
        // Only the pinned editor services receive this context. Never register it with AppStore.
        let parent = url.deletingLastPathComponent()
        guard let root = LibraryRootIdentity.capture(at: parent) else { throw CocoaError(.fileReadNoPermission) }
        let id = standaloneID(for: url)
        let scope = LibraryRecord(id: id.libraryID, displayName: url.lastPathComponent, rootPath: parent.path, exclusions: [], rootIdentity: root)
        return Self(url: url, scope: scope, id: id, connected: false)
    }

    func load() throws -> LoadedDocument {
        do {
            return try DocumentLoader.loadStandalone(documentID: id, in: scope)
        } catch {
            let state = ICloudDrive.current.metadata(at: url)
            if state.needsDownload || state.availability == .unavailable {
                throw FileOpenError("Download “\(id.fileName)” in Finder, then reopen it.")
            }
            throw error
        }
    }
}

struct FileOpenError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor @Observable
final class MarkdownWindows {
    struct PendingLink {
        let url: URL
        let heading: String?
    }

    var pendingLink: PendingLink?
    private weak var quitFailure: MarkdownWindow?
    var quitting = false {
        didSet {
            if !quitting, let window = quitFailure {
                quitFailure = nil
                present(window)
            }
        }
    }

    weak var store: AppStore? {
        didSet { store?.standaloneWindows = self }
    }

    var present: (MarkdownWindow) -> Void = { $0.show() }

    func contains(_ url: URL) -> Bool {
        windows.keys.contains { $0.standardizedFileURL == url.standardizedFileURL }
    }

    var windows: [URL: MarkdownWindow] = [:]
    weak var key: MarkdownWindow?

    /// A folder may have been added after a standalone edit. Both Finder and
    /// note links must recover the same window or draft before opening a new editor.
    func openIfStandalone(_ target: MarkdownTarget, heading: NoteLink.Heading?) async throws -> Bool {
        guard let store, !quitting else { return true }
        if let window = windows[target.url] {
            try await window.reopen(heading)
            return true
        }
        let file: MarkdownTarget
        if target.connected {
            guard store.sourceEditor.session.documentID != target.id else { return false }
            file = try await Task.detached(priority: .userInitiated) { try MarkdownTarget.standalone(target.url) }.value
        } else {
            file = target
        }
        let hasDraft: Bool
        if case .loaded = await store.looseDrafts.loadResult(for: file.id) {
            hasDraft = true
        } else {
            guard !target.connected else { return false }
            hasDraft = false
        }
        try Task.checkCancellation()
        let drive = ICloudDrive.current
        let loaded = try await Task.detached(priority: .userInitiated) {
            let state = drive.metadata(at: file.url)
            guard !state.needsDownload, state.availability != .unavailable else {
                throw FileOpenError("Download “\(file.id.fileName)” in Finder, then reopen it.")
            }
            return try file.load()
        }.value
        try Task.checkCancellation()
        guard !quitting else { return true }
        if let window = windows[file.url] {
            try await window.reopen(heading)
            return true
        }
        let window = MarkdownWindow(target: file, document: loaded, store: store, owner: self)
        window.hasPrivateDraft = hasDraft
        windows[file.url] = window
        window.follow(heading)
        present(window)
        return true
    }

    static func quitNotice(canSave: Bool) -> String {
        canSave
            ? "Save your changes, or close this window and choose Keep a Copy before quitting."
            : "Close this window and choose Keep a Copy before quitting."
    }

    func canQuit() -> Bool {
        guard windows.values.allSatisfy({ $0.endEditing() }) else { return false }
        guard let window = windows.values.first(where: { $0.needsAttention && !$0.canFinishAutomatically }) else { return true }
        present(window)
        window.notice = Self.quitNotice(canSave: window.paneState.isStandardSaveEnabled)
        return false
    }

    var hasPendingAutosaves: Bool { windows.values.contains { $0.canFinishAutomatically } }

    func flushAutosaves() async -> Bool {
        for window in Array(windows.values) where window.session.savesAutomatically {
            let flushed = await window.session.prepareForQuit()
            if !flushed || window.session.hasUnsavedChanges {
                window.notice = Self.quitNotice(canSave: window.session.paneState.isStandardSaveEnabled)
                if quitting { quitFailure = window } else { present(window) }
                return false
            }
        }
        return true
    }
}

extension AppSceneCoordinator {
    func chooseMarkdown() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentFormat.markdownExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do { try await self.openMarkdownFile(url) }
                catch { NSAlert(error: error).runModal() }
            }
        }
    }

    func openMarkdownFile(_ url: URL, heading: String? = nil) async throws {
        guard let store = files.store else { throw CocoaError(.fileReadUnknown) }
        let libraries = store.libraries
        let target = try await Task.detached(priority: .userInitiated) {
            try MarkdownTarget.resolve(url, libraries: libraries)
        }.value
        try Task.checkCancellation()
        guard !isTerminating, !files.quitting else { return }
        if !target.connected || files.contains(target.url) {
            if try await files.openIfStandalone(target, heading: heading.map { .init(title: $0) }) { return }
        }
        guard !isTerminating, !files.quitting, !Task.isCancelled else { return }
        guard let live = store.library(for: target.id.libraryID), live.rootPath == target.scope.rootPath,
              live.rootIdentity == target.scope.rootIdentity, live.exclusions == target.scope.exclusions else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        _ = openMainWindow()
        if store.currentDocumentID == target.id, store.sourceEditor.isEditing {
            store.cancelPendingOpen()
            store.noteDrafts.park()
            store.closeWhatsNew()
            if heading != nil { throw FileOpenError("Switch to the reader to jump to a heading.") }
            return
        }
        let navigation = heading.map {
            NavigationEntry(documentID: target.id, anchor: nil, mode: .read, linkHeading: .init(title: $0))
        }
        store.startDocumentOpen(DocumentOpenRequest(id: target.id, navigation: navigation, external: .finder))
        // Keep Finder events ordered for local files. A slow transfer must
        // release the queue so a later request can supersede it.
        let load = store.loadTask
        for await pending in Observations({ store.hasPendingReaderOpen && store.documentDownload == nil }) {
            if !pending { break }
        }
        if store.documentDownload?.phase == .waiting { return }
        await load?.value
        if heading != nil { await store.renderTask?.value }
    }
}
