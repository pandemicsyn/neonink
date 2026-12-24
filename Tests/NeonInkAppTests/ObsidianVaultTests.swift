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

    @Test func `unavailable vault keeps the selected location for Finder and retry`() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appending(path: "Unreachable", directoryHint: .isDirectory)
        let result = VaultPreview.inspectFolder(vault, libraries: [])
        #expect(result.root == LibraryFileSystem.canonicalDirectoryURL(for: vault))
        #expect(result.destination == nil)
        #expect(result.problem != nil)
        #expect(result.markdown == 0)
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

    @Test func `preview prunes excluded folders and links and ignores unconfirmed placeholders`() throws {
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
        #expect(preview.attachments.isEmpty)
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
        #expect(legacy.unavailable.isEmpty)
        #expect(legacy.markdown == 1)
        #expect(legacy.destination != nil)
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

    @Test func `known paths distinguish shared parents without resolving stale locations`() {
        let paths = ["/Missing/Archive/Trips/Northlight", "/Missing/Fieldwork/Trips/Northlight", "/Missing/Cloud/Coastlines",
                     "/Missing/Fieldwork/Trips/Northlight/Journal"]
        let urls = paths.map { URL(filePath: $0, directoryHint: .isDirectory) }
        let labels = VaultLocation.labels(for: urls)
        #expect(labels.map(\.id) == urls)
        #expect(labels.map(\.context) == ["Archive › Trips", "Fieldwork › Trips", "Cloud", "Fieldwork › Trips › Northlight"])
        #expect(labels.map(\.accessibilityLabel) == [
            "Northlight, Archive › Trips", "Northlight, Fieldwork › Trips",
            "Coastlines, Cloud", "Journal, Fieldwork › Trips › Northlight"
        ])
    }

    @Test func `retry keeps optional media separate from required notes`() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let placeholder = root.appending(path: ".Sunrise.md.icloud")
        try Data().write(to: placeholder)
        try Data().write(to: root.appending(path: ".Harbour.jpg.icloud"))
        try Data().write(to: root.appending(path: "Guide.html"))
        let drive = ICloudDrive { url in
            let remote = url.pathExtension == "icloud" || url.pathExtension == "html"
            return ICloudMetadata(isUbiquitous: true, availability: remote ? .cloudOnly : .local)
        }
        let cloud = ICloudDrive.$current.withValue(drive) { VaultPreview.inspectFolder(root, libraries: []) }
        #expect(cloud.destination != nil)
        #expect(cloud.unavailable.isEmpty)
        #expect(cloud.markdown == 1 && cloud.html == 1 && cloud.cloudDocuments == 2)
        #expect(cloud.attachments == ["Harbour.jpg"])
        let blocked = ICloudDrive.$current.withValue(drive) {
            VaultPreview.inspectFolder(root, libraries: []) { _ in false }
        }
        #expect(blocked.destination == nil)
        try FileManager.default.moveItem(at: placeholder, to: root.appending(path: "Sunrise.md"))
        let ready = ICloudDrive.$current.withValue(drive) { VaultPreview.inspectFolder(root, libraries: []) }
        #expect(ready.cloudDocuments == 1)
        #expect(ready.destination != nil)
        #expect(ready.unavailable.isEmpty)
        #expect(ready.attachments == ["Harbour.jpg"])
        #expect(ready.markdown == 1)
        #expect(ready.retryAnnouncement(after: blocked) == "Ready to add this library.")
        #expect(blocked.retryAnnouncement(after: blocked) == nil)
    }

    @Test @MainActor func `nested alias opens five notes in one expanded private library and rejects replacements`() async throws {
        let base = try fixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: base) }
        let root = base.appending(path: "Northlight")
        let child = root.appending(path: "Trips/Journal")
        let alias = base.appending(path: "Shortcut")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: child)
        try Data().write(to: root.appending(path: "Outside.md"))
        for index in 1...5 { try Data().write(to: child.appending(path: "\(index).md")) }
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appending(path: "state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try #require(store.addLibrary(url: root))
        for _ in 0..<200 {
            if store.latestSnapshotsByLibrary[library.id] != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let nested = VaultPreview.inspectFolder(alias, libraries: store.libraries)
        #expect(nested.root?.path == child.path)
        #expect(nested.selectableChild(in: store) == "Trips/Journal")
        let offline = VaultPreview.inspectFolder(alias, libraries: store.libraries) { _ in false }
        #expect(offline.selectableChild(in: store) == nil)
        #expect(nested.retryAnnouncement(after: offline) == "Ready to open the existing library.")
        #expect(!nested.confirms(offline))
        store.listFilterQuery = "Outside"
        #expect(nested.open(in: store))
        #expect(store.vaultFolderReveal == DocumentID(libraryID: library.id, relativePath: "Trips/Journal"))
        #expect(store.selectedSidebar == .folder(libraryID: library.id, relativePath: "Trips/Journal"))
        #expect(store.expandedLibraryIDs.contains(library.id))
        #expect(store.expandedFolderIDs.contains("\(library.id.uuidString)::Trips"))
        #expect(store.visibleDocuments.count == 5)
        #expect(store.libraries.count == 1)
        #expect(store.mcpAccessLevelsByLibrary.values.allSatisfy { !$0.allowsRead })
        var excluded = library
        excluded.exclusions = ["Trips"]
        let skipped = VaultPreview.inspectFolder(alias, libraries: [excluded])
        #expect(skipped.childExcluded)
        #expect(skipped.selectableChild(in: store) == nil)
        #expect(!skipped.open(in: store))
        #expect(!nested.confirms(skipped))
        try fm.moveItem(at: child, to: root.appending(path: "Old"))
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        #expect(!nested.confirms(VaultPreview.inspectFolder(alias, libraries: store.libraries)))
        #expect(!nested.open(in: store))
        #expect(store.updateLibraryExclusions(id: library.id, exclusions: ["Trips"]))
        #expect(skipped.open(in: store))
        #expect(store.selectedSidebar == .library(library.id))
        #expect(store.libraries.first?.exclusions == ["Trips"])
        try fm.moveItem(at: root, to: base.appending(path: "Previous"))
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        #expect(!nested.open(in: store))
        #expect(VaultPreview.inspectFolder(child, libraries: [library]).destination == nil)
    }
}
