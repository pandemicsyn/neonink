import Foundation
@testable import NeonInk
import NeonInkCore
import Testing

@MainActor struct BearConversionPlanTests {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    private var source: URL { root.appending(path: "Export") }
    private var destination: URL { root.appending(path: "Notes") }

    private func put(_ path: String, _ text: String) throws {
        let file = source.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func preview(_ url: URL, parent: URL? = nil, archived: Bool = false, trashed: Bool = false) async throws -> BearConversionPlan {
        try await BearConversionPlan.prepare(source: url, parent: parent ?? root, name: "Notes", archived: archived, trashed: trashed, libraries: [])
    }

    private func makeStore() -> AppStore {
        AppStore(persistence: PersistenceStore(fileURL: root.appending(path: "Profile/state.json")),
                 changeMonitor: LibraryChangeMonitor(), autoLaunchRestore: false)
    }

    @Test func `private library`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "# Coast\n#work/trips #travel\n![Map](assets/map.png)"
        try put("Coast.textbundle/text.md", original)
        try put("Coast.textbundle/assets/map.png", "pixels")
        try put("Coast.textbundle/info.json", #"{"net.shinyfrog.bear":{"uniqueIdentifier":"coast"}}"#)
        let store = makeStore()
        defer { store.shutdownMonitoring() }
        let plan = try await preview(source.appending(path: "Coast.textbundle"))
        #expect(plan.noteCount == 1 && plan.attachmentCount == 1)
        #expect(plan.items.compactMap(\.children).first?.first?.id == "Coast-assets/map.png")
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        let library = try await plan.open(in: store)
        await #expect(throws: (any Error).self) {
            try await PersistenceStore(fileURL: root.appending(path: "Missing/state.json")).saveBearRecord(plan.snapshot.notePathsByID, libraryID: library.id)
        }
        try await store.persistence.saveBearRecord(plan.snapshot.notePathsByID, libraryID: library.id)
        await store.lastMonitoringTask?.value
        #expect(store.persistence.load().libraries.map(\.id) == [library.id])
        #expect(store.selectedSidebar == .library(library.id))
        #expect(store.reviewInboxEntries.isEmpty)
        let granted = store.mcpAccessLevelsByLibrary.values.contains(where: \.allowsRead)
        #expect(!granted)
        let record = root.appending(path: "Profile/Bear-\(library.id.uuidString).json")
        #expect(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: record)) == ["coast": "Coast.md"])
        #expect(try FileManager.default.subpathsOfDirectory(atPath: destination.path).sorted() == ["Coast-assets", "Coast-assets/map.png", "Coast.md"])
        #expect(try String(contentsOf: destination.appending(path: "Coast.md"), encoding: .utf8) == original.replacingOccurrences(of: "assets/", with: "Coast-assets/"))
        #expect(try Data(contentsOf: destination.appending(path: "Coast-assets/map.png")) == Data("pixels".utf8))
        #expect(try Data(contentsOf: source.appending(path: "Coast.textbundle/text.md")) == Data(original.utf8))
        let attrs = try FileManager.default.attributesOfItem(atPath: record.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        store.removeLibrary(id: library.id)
        await store.flushPendingLibraryRemovalCleanup()
        #expect(!FileManager.default.fileExists(atPath: record.path))
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func `rebuild selection`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for flag in ["archived", "trashed", "locked"] {
            try put("\(flag).textbundle/text.md", "#meeting notes# [[Missing]]")
            try put("\(flag).textbundle/info.json", """
            {"net.shinyfrog.bear":{"\(flag)":true}}
            """)
        }
        try put(".DS_Store", "metadata")
        let empty = try await preview(source)
        #expect(empty.warnings.count == 1)
        #expect(empty.noteCount == 0)
        #expect(empty.skipped == "Skipped 1 archived · 1 trashed · 1 locked")
        #expect(empty.warnings.first?.contains("locked.textbundle") == true)
        let archive = try await preview(source, archived: true)
        #expect(archive.snapshot.paths == ["archived.md"])
        #expect(archive.warnings.contains { $0.contains("Missing") })
        #expect(archive.warnings.contains { $0.contains("#meeting-notes") })
        let trash = try await preview(source, trashed: true)
        #expect(trash.snapshot.paths == ["trashed.md"])
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func `cancelled and conflicting imports do not register`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Note.md", "Original")
        let store = makeStore()
        defer { store.shutdownMonitoring() }
        let plan = try await preview(source.appending(path: "Note.md"))
        let task = Task { try await plan.open(in: store) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        try Data("Existing".utf8).write(to: destination)
        await #expect(throws: BearImport.Failure.conflict("Notes")) { try await plan.open(in: store) }
        #expect(store.libraries.isEmpty)
        #expect(try Data(contentsOf: destination) == Data("Existing".utf8))
        try FileManager.default.removeItem(at: destination)
        _ = try await plan.open(in: store)
        #expect(store.libraries.count == 1)
    }

    @Test func `new overlap blocks publication`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Note.md", "Original")
        let parent = root.appending(path: "Shared")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let store = makeStore()
        defer { store.shutdownMonitoring() }
        let plan = try await preview(source, parent: parent)
        _ = try #require(store.addLibrary(url: parent))
        await #expect(throws: BearConversionPlan.Problem.self) { try await plan.open(in: store) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
        let moved = root.appending(path: "Moved")
        try FileManager.default.moveItem(at: parent, to: moved)
        let retry = try await preview(source, parent: moved)
        await #expect(throws: BearConversionPlan.Problem.self) { try await retry.open(in: store) }
    }

    @Test func `backup preserves original and reports renames`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ["One/Journal.textbundle/text.md", "Two/Journal.textbundle/text.md"]
        for path in paths { try put(path, path) }
        let backup = root.appending(path: "Travel.bear2bk")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = source
        zip.arguments = ["-qX", backup.path] + paths
        try zip.run()
        zip.waitUntilExit()
        try #require(zip.terminationStatus == 0)
        let original = try Data(contentsOf: backup)
        let plan = try await preview(backup)
        #expect(plan.warnings.contains { $0.contains("Journal (2).md") })
        let store = makeStore()
        defer { store.shutdownMonitoring() }
        _ = try await plan.open(in: store)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted() == ["Journal (2).md", "Journal.md"])
        #expect(try Data(contentsOf: backup) == original)
    }

    @Test func `registration retry requires original folder`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Note.md", "Original")
        let store = makeStore()
        defer { store.shutdownMonitoring() }
        let plan = try await preview(source)
        try put("Note.md", "Edited after preview")
        let identity = try plan.snapshot.publish {}
        let saved = root.appending(path: "Saved")
        try FileManager.default.moveItem(at: destination, to: saved)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        #expect(throws: BearConversionPlan.Problem.self) { try plan.register(in: store, identity: identity) }
        #expect(store.libraries.isEmpty)
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: saved, to: destination)
        _ = try plan.register(in: store, identity: identity)
        #expect(try String(contentsOf: destination.appending(path: "Note.md"), encoding: .utf8) == "Original")
    }
}
