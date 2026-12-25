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
        #expect(empty.summary == "0 notes")
        #expect(empty.skipped == "Skipped 1 archived · 1 trashed · 1 locked")
        #expect(empty.warnings.first?.message.contains("locked.textbundle") == true)
        let archive = try await preview(source, archived: true)
        #expect(archive.snapshot.paths == ["archived.md"])
        #expect(archive.warnings.contains { $0.message.contains("Missing") })
        #expect(archive.warnings.contains { $0.message.contains("#meeting-notes") })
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
        #expect(plan.warnings.contains { $0.message.contains("Journal (2).md") })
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

    @Test func `copy distinguishes pickers accessibility privacy and retries`() {
        #expect(BearImportCopy.reassurance == "Convert notes to Markdown in a new folder. Your originals stay untouched.")
        #expect(BearImportCopy.pickerLabel(selectSource: true) == "Import from")
        #expect(BearImportCopy.pickerPlaceholder(selectSource: true) == "Bear backup or export")
        #expect(BearImportCopy.pickerButtonTitle(selectSource: true) == "Choose Export…")
        #expect(BearImportCopy.pickerLabel(selectSource: false) == "Save in")
        #expect(BearImportCopy.pickerPlaceholder(selectSource: false) == "Folder for your copies")
        #expect(BearImportCopy.pickerButtonTitle(selectSource: false) == "Choose Folder…")
        #expect(BearImportCopy.attachmentTip == "For Markdown with attachments, choose the whole export folder. You can also open a Bear backup (.bear2bk), a TextBundle or a Markdown file.")
        #expect(BearImportCopy.pickerAccessibilityLabel(selectSource: true) == "Choose a Bear backup or export")
        #expect(BearImportCopy.pickerAccessibilityLabel(selectSource: false) == "Choose where to save the copies")
        #expect(BearImportCopy.pickerAccessibilityValue(for: nil).isEmpty)
        #expect(BearImportCopy.pickerAccessibilityValue(for: URL(fileURLWithPath: "/tmp/Archive.bear2bk")) == "Archive.bear2bk")
        #expect(BearImportCopy.pickerAccessibilityValue(for: URL(fileURLWithPath: "/tmp/Meadow.md")) == "Meadow.md")
        #expect(BearImportCopy.pickerAccessibilityValue(for: URL(fileURLWithPath: "/tmp/Notes")) == "Notes")
        #expect(BearImportCopy.privacyNotice == "Importing won’t share your library with agents or add requests to your Inbox.")
        #expect(BearImportCopy.previewNotice == "We’ll import the version you previewed. If you’ve changed the export, go back and preview it again.")
        #expect(BearImportCopy.actionTitle(hasImportedLibrary: false, hasPendingRegistration: false) == "Import")
        #expect(BearImportCopy.actionTitle(hasImportedLibrary: false, hasPendingRegistration: true) == "Retry Adding Library")
        #expect(BearImportCopy.actionTitle(hasImportedLibrary: true, hasPendingRegistration: false) == "Try Again")
        #expect(BearImportCopy.recordMissingDescription == "Your notes are ready. We couldn’t save the list matching Bear notes to their new files.")
        #expect(BearImportCopy.recordRetryNote == "This won’t import your notes again.")
        #expect(BearImportCopy.recordRetryProblem == "Check free space and permissions for Neon Ink’s app data, then try again.")
    }

    @Test func `counts hide empty categories and keep zero notes`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("One.md", "First")
        try put("Two.md", "Second")
        let plain = try await preview(source)
        #expect(plain.summary == "2 notes")
        #expect(plain.skipped == nil)

        try put("Two.md", "![Map](map.png)")
        try put("map.png", "pixels")
        let withAttachment = try await preview(source)
        #expect(withAttachment.summary == "2 notes · 1 attachment")
        #expect(withAttachment.skipped == nil)

        try put("Secret.textbundle/info.json", #"{"net.shinyfrog.bear":{"encrypted":1}}"#)
        let withLocked = try await preview(source)
        #expect(withLocked.summary == "2 notes · 1 attachment")
        #expect(withLocked.skipped == "Skipped 1 locked")
    }

    @Test func `preview uses earlier snapshot until refreshed`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Journal.md", "Before edit")
        let first = try await preview(source)
        try put("Journal.md", "After edit")
        let store = makeStore()
        defer { store.shutdownMonitoring() }
        _ = try await first.open(in: store)
        #expect(try String(contentsOf: destination.appending(path: "Journal.md"), encoding: .utf8) == "Before edit")

        let second = try await BearConversionPlan.prepare(
            source: source, parent: root, name: "Notes Refreshed", archived: false, trashed: false, libraries: store.libraries
        )
        _ = try await second.open(in: store)
        #expect(try String(contentsOf: root.appending(path: "Notes Refreshed/Journal.md"), encoding: .utf8) == "After edit")
    }

    @Test func `missing links distinguish notes files and unknown targets`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let body = """
        [](bear://x-callback-url/open-note?id=112233)
        [Trail Plan](bear://x-callback-url/open-note?id=445566)
        ![](assets/photo.png)
        [](mystery)
        """
        try put("Meadow.md", body)
        let plan = try await preview(source)
        #expect(plan.warnings.count == 4)
        #expect(plan.warnings[0].message == "“Meadow.md” links to a note we couldn’t find. We’ll leave the link as it is.")
        #expect(plan.warnings[0].details == ["Bear ID: 112233"])
        #expect(plan.warnings[1].message == "“Meadow.md” links to “Trail Plan”, a note we couldn’t find. We’ll leave the link as it is.")
        #expect(plan.warnings[1].details == ["Bear ID: 445566"])
        #expect(plan.warnings[2].message == "“Meadow.md” links to a file we couldn’t find. We’ll leave the link as it is.")
        #expect(plan.warnings[2].details == ["Target: assets/photo.png"])
        #expect(plan.warnings[3].message == "“Meadow.md” links to an item we couldn’t find. We’ll leave the link as it is.")
        #expect(plan.warnings[3].details == ["Target: mystery"])

        let store = makeStore()
        defer { store.shutdownMonitoring() }
        _ = try await plan.open(in: store)
        #expect(try String(contentsOf: destination.appending(path: "Meadow.md"), encoding: .utf8) == body)
    }

    @Test func `many notes with the same title keep each link warning readable`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 1...10 {
            try put("Note\(index).textbundle/info.json", #"{"net.shinyfrog.bear":{"title":"Shared"}}"#)
            try put("Note\(index).textbundle/text.md", "Note \(index)")
        }
        try put("Index.textbundle/text.md", "[[Shared]] and [[Missing]]")
        let plan = try await preview(source)
        #expect(plan.snapshot.warnings == [.ambiguous("Index.textbundle/text.md", "Shared"), .missing("Index.textbundle/text.md", "Missing")])
        #expect(plan.warnings.first?.details.contains { $0.hasSuffix("and 5 more") } == true)
    }

    @Test func `ambiguous links and repeated bear ids use separate warnings`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("First.textbundle/info.json", #"{"net.shinyfrog.bear":{"uniqueIdentifier":"dup-id","title":"Shared"}}"#)
        try put("First.textbundle/text.md", "One")
        try put("Second.textbundle/info.json", #"{"net.shinyfrog.bear":{"uniqueIdentifier":"dup-id","title":"Shared"}}"#)
        try put("Second.textbundle/text.md", "Two")
        try put("Index.textbundle/text.md", "[[Shared]]")

        let plan = try await preview(source)
        let duplicate = try #require(plan.warnings.first { $0.message == "Two notes share the same Bear ID." })
        #expect(duplicate.details.contains("Bear ID: dup-id"))
        #expect(duplicate.details.contains { $0.contains("First.textbundle/text.md") && $0.contains("Second.textbundle/text.md") })

        let ambiguous = try #require(plan.warnings.first { $0.message.contains("could open more than one note. We’ll leave it unchanged.") })
        #expect(ambiguous.message == "The link “Shared” in “Index.md” could open more than one note. We’ll leave it unchanged.")
        #expect(ambiguous.details.contains { $0.contains("First.md") && $0.contains("Second.md") })
        #expect(plan.snapshot.notePathsByID["dup-id"] == nil)
        #expect(plan.snapshot.warnings.contains(.ambiguous("Second.textbundle/text.md", "dup-id")))

        let store = makeStore()
        defer { store.shutdownMonitoring() }
        _ = try await plan.open(in: store)
        #expect(try String(contentsOf: destination.appending(path: "Index.md"), encoding: .utf8) == "[[Shared]]")
        #expect(FileManager.default.fileExists(atPath: destination.appending(path: "First.md").path))
        #expect(FileManager.default.fileExists(atPath: destination.appending(path: "Second.md").path))
    }

    @Test func `overlap message covers parent child and exact library matches`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Note.md", "Hi")
        let outer = root.appending(path: "Outer")
        let inner = outer.appending(path: "Inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let store = makeStore()
        defer { store.shutdownMonitoring() }
        _ = try #require(store.addLibrary(url: inner))

        let cases: [(URL, String)] = [
            (inner, "Child"),
            (root, "Outer"),
            (outer, "Inner")
        ]
        for (parent, name) in cases {
            do {
                _ = try await BearConversionPlan.prepare(
                    source: source, parent: parent, name: name, archived: false, trashed: false, libraries: store.libraries
                )
                Issue.record("Expected overlap error for \(parent.path)/\(name)")
            } catch {
                #expect(error as? BearConversionPlan.Problem == .overlap)
                let notice = BearConversionPlan.notice(for: error)
                #expect(notice.message == "Choose a separate folder for your Bear notes. It can’t contain another library or sit inside one.")
                #expect(notice.highlightSaveIn)
            }
        }
    }

    @Test func `folder name errors name specific rules and keep byte limit in details`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Note.md", "Hi")

        let emojiName = String(repeating: "😀", count: 64)
        let checks: [(String, String, String)] = [
            (emojiName, "Choose a shorter folder name like “Bear Notes”.", "255 UTF-8 bytes (this name is 256 bytes)"),
            (".Hidden", "Choose a folder name that doesn’t start with a period, like “Bear Notes”.", "255 UTF-8 bytes"),
            ("Bear/Notes", "Choose a folder name without slashes, like “Bear Notes”.", "255 UTF-8 bytes"),
            ("Bear:Notes", "Choose a folder name without colons, like “Bear Notes”.", "255 UTF-8 bytes"),
            (".Bear/Notes:2026", "Try a short folder name like “Bear Notes”. Leave out slashes and colons, and don’t start with a period.", "255 UTF-8 bytes")
        ]
        for (badName, expectedMessage, expectedDetail) in checks {
            do {
                _ = try await BearConversionPlan.prepare(
                    source: source, parent: root, name: badName, archived: false, trashed: false, libraries: []
                )
                Issue.record("Expected invalidName for \(badName)")
            } catch {
                let notice = BearConversionPlan.notice(for: error)
                #expect(notice.message == expectedMessage)
                #expect(notice.details.contains { $0.contains(expectedDetail) })
            }
        }

        let valid = try await BearConversionPlan.prepare(
            source: source, parent: root, name: "Bear Notes", archived: false, trashed: false, libraries: []
        )
        #expect(valid.noteCount == 1)
    }

    @Test func `source failures distinguish empty damaged and oversized exports`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let expectedLimits = "Limits: up to 20,000 entries, 256 MiB total and 64 MiB per file."

        let emptyDir = root.appending(path: "Empty")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        do {
            _ = try await preview(emptyDir)
            Issue.record("Expected empty export error")
        } catch {
            let notice = BearConversionPlan.notice(for: error)
            #expect(notice.message == "We didn’t find any Bear notes in this export. Check that it contains Bear notes, or choose a different export.")
            #expect(notice.details == [expectedLimits])
        }

        let damaged = root.appending(path: "Damaged.bear2bk")
        try Data("not a zip".utf8).write(to: damaged)
        do {
            _ = try await preview(damaged)
            Issue.record("Expected damaged backup error")
        } catch {
            let notice = BearConversionPlan.notice(for: error)
            #expect(notice.message == "We couldn’t read this export. Check that it contains Bear notes, or try a smaller export.")
            #expect(notice.details == [expectedLimits])
            #expect(!notice.details.joined().contains(" MB"))
        }

        try put("Huge.md", "")
        let handle = try FileHandle(forWritingTo: source.appending(path: "Huge.md"))
        try handle.truncate(atOffset: UInt64(64 << 20) + 1)
        try handle.close()
        do {
            _ = try await preview(source)
            Issue.record("Expected oversized file error")
        } catch {
            let notice = BearConversionPlan.notice(for: error)
            #expect(notice.message == "“Huge.md” is larger than the 64 MiB per-file limit. Try a smaller export.")
            #expect(notice.details.contains(expectedLimits))
        }
    }

    @Test func `empty selection names only applicable switches`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }

        let archivedDir = root.appending(path: "OnlyArchived")
        try FileManager.default.createDirectory(at: archivedDir.appending(path: "A.textbundle"), withIntermediateDirectories: true)
        try Data("Hi".utf8).write(to: archivedDir.appending(path: "A.textbundle/text.md"))
        try Data(#"{"net.shinyfrog.bear":{"archived":1}}"#.utf8).write(to: archivedDir.appending(path: "A.textbundle/info.json"))
        let onlyArchived = try await preview(archivedDir)
        #expect(onlyArchived.noteCount == 0)
        #expect(onlyArchived.emptySelectionMessage == "Go back to include archived notes, or choose a different export.")

        let trashedDir = root.appending(path: "OnlyTrashed")
        try FileManager.default.createDirectory(at: trashedDir.appending(path: "T.textbundle"), withIntermediateDirectories: true)
        try Data("Hi".utf8).write(to: trashedDir.appending(path: "T.textbundle/text.md"))
        try Data(#"{"net.shinyfrog.bear":{"trashed":1}}"#.utf8).write(to: trashedDir.appending(path: "T.textbundle/info.json"))
        let onlyTrashed = try await preview(trashedDir)
        #expect(onlyTrashed.noteCount == 0)
        #expect(onlyTrashed.emptySelectionMessage == "Go back to include notes in the Trash, or choose a different export.")

        let lockedDir = root.appending(path: "OnlyLocked")
        try FileManager.default.createDirectory(at: lockedDir.appending(path: "L.textbundle"), withIntermediateDirectories: true)
        try Data(#"{"net.shinyfrog.bear":{"encrypted":1}}"#.utf8).write(to: lockedDir.appending(path: "L.textbundle/info.json"))
        let oneLocked = try await preview(lockedDir)
        #expect(oneLocked.noteCount == 0)
        #expect(oneLocked.emptySelectionMessage == "Unlock this note in Bear and export again, or choose a different export.")

        try FileManager.default.createDirectory(at: lockedDir.appending(path: "L2.textbundle"), withIntermediateDirectories: true)
        try Data(#"{"net.shinyfrog.bear":{"encrypted":1}}"#.utf8).write(to: lockedDir.appending(path: "L2.textbundle/info.json"))
        let twoLocked = try await preview(lockedDir)
        #expect(twoLocked.emptySelectionMessage == "Unlock these notes in Bear and export again, or choose a different export.")
    }

    @Test func `registration and cleanup notices expose safe selectable details`() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try put("Note.md", "Original")
        let plan = try await preview(source)

        let regNotice = BearConversionPlan.notice(
            for: BearConversionPlan.Problem.registration(destination, FilesystemIdentity(systemNumber: 1, fileNumber: 2))
        )
        #expect(regNotice.message == "Your notes are in “Notes”, but we couldn’t add it to Neon Ink. Check the folder in Finder, then try again.")
        #expect(regNotice.details == ["Folder: \(destination.path)"])

        let unverifiedCleanup = BearConversionPlan.notice(for: BearImport.Failure.cleanup(".bear-unverified"), destination: destination)
        #expect(unverifiedCleanup.message == "The import stopped. A hidden folder may still be in “\(root.lastPathComponent)”. Check it in Finder before trying again.")
        #expect(unverifiedCleanup.details == ["Save location: \(root.path)", "Hidden folder: .bear-unverified"])
        #expect(unverifiedCleanup.stageLocation == nil)

        do {
            _ = try plan.snapshot.publishWithStageTracking {
                let stage = try #require(FileManager.default.contentsOfDirectory(atPath: root.path).first { $0.hasPrefix(".bear-") })
                try Data().write(to: root.appending(path: stage + "/unexpected"))
                throw CancellationError()
            }
            Issue.record("Expected CleanupFailure")
        } catch let failure as BearImport.CleanupFailure {
            let notice = BearConversionPlan.notice(for: failure)
            #expect(notice.message == "The import stopped. A hidden folder may still be in “\(root.lastPathComponent)”. Check it in Finder before trying again.")
            #expect(notice.details == ["Save location: \(root.path)", "Hidden folder: \(failure.stage.name)"])
            let verifiedURL = try #require(BearImport.verifiedStageURL(for: failure.stage))
            #expect(verifiedURL.lastPathComponent == failure.stage.name)

            try FileManager.default.removeItem(at: verifiedURL)
            #expect(BearImport.verifiedStageURL(for: failure.stage) == nil)
            try FileManager.default.createDirectory(at: verifiedURL, withIntermediateDirectories: false)
            #expect(BearImport.verifiedStageURL(for: failure.stage) == nil)
        }
    }
}
