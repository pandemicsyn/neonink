import Foundation
@testable import NeonInk
import NeonInkCore
import Testing

struct ObsidianVaultTests {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    @Test func `folder aware scan preserves empty folders and prunes before collecting`() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["Journal/Empty", "Offline", ".obsidian", "build"] {
            try FileManager.default.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appending(path: "Offline/Note.md"))
        let library = LibraryRecord(displayName: "Vault", rootPath: root.path)
        var all = Set<String>()
        let normal = try LibraryFileSystem.scanLibrary(library, folders: &all).get()
        #expect(all == ["Journal", "Journal/Empty", "Offline"])
        #expect(normal.map(\.relativePath) == ["Offline/Note.md"])
        let documents = try LibraryFileSystem.scanLibrary(library).get()
        #expect(documents == normal)
        var local = Set<String>()
        let visible = try LibraryFileSystem.scanLibrary(library, folders: &local) { _, path, _, _ in
            path != "Offline"
        }.get()
        #expect(local == ["Journal", "Journal/Empty"])
        #expect(visible.isEmpty)
    }

    @Test func `registry ignores bad records and keeps stale hints`() {
        let data = Data(#"{"vaults":{"a":{"path":"/Notes/One/"},"b":{"path":"/Notes/One"},"c":false,"d":{"path":"relative"},"e":{"path":"/"},"f":{"path":"/x/../"}}}"#.utf8)
        #expect(ObsidianRegistry.suggestions(from: data).map(\.path) == ["/Notes/One"])
        #expect(ObsidianRegistry.suggestions(from: Data("{".utf8)).isEmpty)
    }

    @Test func `preview prunes excluded folders and links and reports placeholders`() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        for name in ["build", ".obsidian", "Photos"] {
            try fm.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true)
        }
        for path in ["build/skip.md", ".obsidian/config.json", "Note.md", "Report.htm", "Photos/.Sky.jpg.icloud"] {
            try Data().write(to: root.appending(path: path))
        }
        try fm.createSymbolicLink(at: root.appending(path: "Alias"), withDestinationURL: root.appending(path: "build"))
        let preview = VaultPreview.inspectFolder(root, libraries: [])
        #expect(preview.markdown == 1)
        #expect(preview.html == 1)
        #expect(preview.excluded == [".obsidian", "build"])
        #expect(preview.attachments == ["Photos/Sky.jpg"])
        #expect(preview.destination != nil)
        try fm.createDirectory(at: root.appending(path: "Attachment.rtfd"), withIntermediateDirectories: true)
        let package = VaultPreview.inspectFolder(root, libraries: []) { $0.pathExtension != "rtfd" }
        #expect(package.attachments.contains("Attachment.rtfd"))
        #expect(package.confirms(preview))
        let offline = VaultPreview.inspectFolder(root, libraries: []) { $0.lastPathComponent != "Note.md" }
        #expect(offline.destination == nil)
        #expect(offline.unavailable == ["Note.md"])
        try Data().write(to: root.appending(path: ".Remote.md.icloud"))
        let legacy = VaultPreview.inspectFolder(root, libraries: [])
        #expect(legacy.unavailable == ["Remote.md"])
        #expect(legacy.destination == nil)
    }

    @Test func `existing exclusions and nested roots`() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appending(path: "Notes")
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path, exclusions: ["Notes"])
        #expect(VaultPreview.inspectFolder(child, libraries: []).destination == nil)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        #expect(VaultPreview.inspectFolder(root, libraries: [library]).excluded == ["Notes"])
        let offline = VaultPreview.inspectFolder(root, libraries: [library]) { _ in false }
        #expect(offline.problem != nil)
        #expect(offline.destination == .existing(.exactDuplicate(existing: library)))
        let nested = VaultPreview.inspectFolder(child, libraries: [library])
        #expect(nested.destination == .existing(.insideExisting(existing: library, relativeSubpath: "Notes")))
        let inner = LibraryRecord(displayName: "Inner", rootPath: child.path)
        #expect(VaultPreview.inspectFolder(root, libraries: [inner]).destination == .existing(.enclosesExisting(existing: inner)))
    }

    @Test @MainActor func `ordinary folder opens once in place and stays private`() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let note = folder.appending(path: "Note.md")
        try Data("# Original".utf8).write(to: note)
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appending(path: "state.json")),
                             changeMonitor: LibraryChangeMonitor(), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let preview = VaultPreview.inspectFolder(folder, libraries: [])
        try FileManager.default.moveItem(at: folder, to: root.appending(path: "Original"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(!preview.open(in: store))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: root.appending(path: "Original"), to: folder)
        #expect(preview.open(in: store))
        await store.lastMonitoringTask?.value
        let existing = VaultPreview.inspectFolder(folder, libraries: store.libraries)
        #expect(existing.open(in: store))
        #expect(store.libraries.map(\.rootPath) == [folder.path])
        #expect(store.reviewInboxEntries.isEmpty)
        let granted = store.mcpAccessLevelsByLibrary.values.contains(where: \.allowsRead)
        #expect(!granted)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Note.md"])
        #expect(try Data(contentsOf: note) == Data("# Original".utf8))
    }
}
