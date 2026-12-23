import AppKit
import CryptoKit
import NeonInkCore
import NeonInkKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class FileOpenQueue {
    private var pending: [URL] = []
    private var handler: ((URL) async -> Void)?
    private var draining = false

    func install(_ handler: @escaping (URL) async -> Void) {
        self.handler = handler
        drain()
    }

    func enqueue(_ urls: [URL]) {
        pending += urls.filter(\.isFileURL)
        drain()
    }

    private func drain() {
        guard let handler, !draining, !pending.isEmpty else { return }
        draining = true
        Task {
            while !pending.isEmpty { await handler(pending.removeFirst()) }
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

    static func standalone(_ url: URL) throws -> Self {
        // Only the pinned editor services receive this context. Never register it with AppStore.
        let parent = url.deletingLastPathComponent()
        guard let root = LibraryRootIdentity.capture(at: parent) else { throw CocoaError(.fileReadNoPermission) }
        let key = SHA256.hash(data: Data(url.path.utf8)).withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        let scope = LibraryRecord(id: UUID(uuid: key), displayName: url.lastPathComponent, rootPath: parent.path, exclusions: [], rootIdentity: root)
        return Self(url: url, scope: scope, id: DocumentID(libraryID: scope.id, relativePath: url.lastPathComponent), connected: false)
    }

    func load() throws -> LoadedDocument {
        try DocumentLoader.loadStandalone(documentID: id, in: scope)
    }
}

struct FileOpenError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor @Observable
final class MarkdownWindows {
    var quitting = false
    weak var store: AppStore? {
        didSet { store?.standaloneWindows = self }
    }

    var present: (MarkdownWindow) -> Void = { $0.show() }

    func contains(_ url: URL) -> Bool {
        windows.keys.contains { $0.standardizedFileURL == url.standardizedFileURL }
    }

    var windows: [URL: MarkdownWindow] = [:]
    weak var key: MarkdownWindow?

    func canQuit() -> Bool {
        guard windows.values.allSatisfy({ $0.endEditing() }) else { return false }
        guard let window = windows.values.first(where: { $0.needsAttention }) else { return true }
        present(window)
        window.notice = "Save your changes or close this window to keep a recovery draft before quitting."
        return false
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
        var target = try await Task.detached(priority: .userInitiated) {
            try MarkdownTarget.resolve(url, libraries: libraries)
        }.value
        try Task.checkCancellation()
        guard !isTerminating, !files.quitting else { return }
        if let window = files.windows[target.url] {
            try await window.reopen(heading)
            return
        }
        if target.connected, store.sourceEditor.session.documentID != target.id {
            let path = target.url
            let loose = try await Task.detached { try MarkdownTarget.standalone(path) }.value
            if case .loaded = await store.looseDrafts.loadResult(for: loose.id) {
                target = loose
            }
            try Task.checkCancellation()
        }
        if target.connected {
            guard store.libraries.contains(where: { $0.id == target.scope.id && $0.rootPath == target.scope.rootPath }) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            _ = openMainWindow()
            if store.currentDocumentID == target.id, store.sourceEditor.isEditing {
                store.noteDrafts.park()
                store.closeWhatsNew()
                if heading != nil { throw FileOpenError("Return to Read to jump to a heading.") }
                return
            }
            store.openDocument(target.id, targetSlug: heading)
            await store.loadTask?.value
            return
        }
        let loaded = try await Task.detached(priority: .userInitiated) { [target] in try target.load() }.value
        try Task.checkCancellation()
        guard !isTerminating, !files.quitting else { return }
        if let window = files.windows[target.url] {
            try await window.reopen(heading)
            return
        }
        let window = MarkdownWindow(target: target, document: loaded, store: store, owner: files)
        try window.jump(heading)
        files.windows[target.url] = window
        files.present(window)
    }
}
