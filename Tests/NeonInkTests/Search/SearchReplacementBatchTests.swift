import Darwin
import Foundation
@testable import NeonInkCore
import Synchronization
import Testing

struct SearchReplacementBatchTests {
    private func seed(_ workspace: URL, count: Int = 30) throws -> LibraryRecord {
        let root = workspace.appendingPathComponent("Notes")
        try writeUTF8("Alpha", to: "A.md", in: root)
        try writeUTF8("Beta", to: "B.md", in: root)
        try writeUTF8("[[Current]] and [report](0.md)", to: "Referrer.md", in: root)
        for number in 0..<(count - 3) {
            try writeUTF8("Before \(number) #before [A](A.md)", to: "\(number).md", in: root, atomic: false)
        }
        return LibraryRecord(displayName: "Notes", rootPath: root.path)
    }

    private func checkAgainstRebuild(_ index: SearchIndex, library: LibraryRecord, targets: [String]) async throws {
        let database = index.databaseURL.deletingLastPathComponent().appendingPathComponent("rebuild.sqlite")
        let reference = try SearchIndex(databaseURL: database)
        _ = try await reference.rebuild(libraries: [library])
        let reopened = try SearchIndex(databaseURL: index.databaseURL)
        let expected = try await reference.indexedDocuments(for: library.id)
        let actual = try await reopened.indexedDocuments(for: library.id)
        #expect(actual.mapValues(\.revision) == expected.mapValues(\.revision))
        #expect(actual.mapValues(\.modified) == expected.mapValues(\.modified))
        #expect(try await reopened.tagDocuments(in: [library]) == reference.tagDocuments(in: [library]))
        #expect(try await reopened.aliases(in: library.id) == reference.aliases(in: library.id))
        for query in ["Before", "Revised", "has:task", "has:attachment", "tag:after"] {
            let actualIDs = try await reopened.search(query, in: [library], limit: .max).map(\.documentID)
            let expectedIDs = try await reference.search(query, in: [library], limit: .max).map(\.documentID)
            #expect(Set(actualIDs) == Set(expectedIDs))
        }
        for target in targets {
            let actualLinks = try await reopened.backlinks(libraryID: library.id, relativePath: target, in: [library])
            let expectedLinks = try await reference.backlinks(libraryID: library.id, relativePath: target, in: [library])
            #expect(actualLinks == expectedLinks)
        }
    }

    @Test func `work depends on the affected share and the cost of discovery`() {
        for size in [1_000, 10_000, 50_000] {
            for count in [1, 2, 20, 21, 100] {
                #expect(SearchLibraryCoverage.prefersBatch(changes: count, documents: size, reuseInventory: true))
                #expect(SearchLibraryCoverage.prefersBatch(changes: count, documents: size, reuseInventory: false))
            }
        }
        for (reuse, limit) in [(true, 100), (false, 500)] {
            #expect(SearchLibraryCoverage.prefersBatch(changes: limit, documents: 1_000, reuseInventory: reuse))
            #expect(!SearchLibraryCoverage.prefersBatch(changes: limit + 1, documents: 1_000, reuseInventory: reuse))
        }
        #expect(!SearchLibraryCoverage.prefersBatch(changes: 21, documents: 120, reuseInventory: true))
        #expect(SearchLibraryCoverage.prefersBatch(changes: 21, documents: 120, reuseInventory: false))
        #expect(SearchLibraryCoverage.prefersBatch(changes: 21, documents: 120, reuseInventory: true, limit: 128))
        #expect(!SearchLibraryCoverage.prefersBatch(changes: 21, documents: 50_000, reuseInventory: true, limit: 20))
        #expect(!SearchLibraryCoverage.prefersBatch(changes: 100, documents: 120, reuseInventory: false))
        #expect(!SearchLibraryCoverage.prefersBatch(changes: 1, documents: 0, reuseInventory: true))
    }

    @Test func `a replacement snapshot still needs discovery for a full sync`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace, count: 120)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let previous = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: previous)
        let paths = Set((0..<21).map { "\($0).md" })
        for path in paths {
            try writeUTF8("Revised \(path) #after [B](B.md)", to: path, in: library.rootURL)
        }
        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: paths)).get()
        try #require(current.hasInheritedInventory)
        let changes = LibraryReconciler.reconcile(previous: previous, current: current)
        try #require(changes.modified.count == paths.count)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        try await coordinator.enqueueSync(for: library, reconciliation: changes, forceFullSync: false, snapshot: current)
        let visited = rows.withLock { $0 }
        #expect(visited == [paths.count])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test func `replacements read only changed rows and match a rebuild after each checkout`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace, count: 1_000)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        var previous = try await scanner.scanSnapshot(for: library).get()
        try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true, snapshot: previous)
        let rows = Mutex<[Int]>([])
        let reads = Mutex<[String]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        await index.observeSyncForTesting { event in
            if case .read(let path) = event { reads.withLock { $0.append(path) } }
        }
        for (iteration, count) in [1, 2, 20, 21, 100].enumerated() {
            let target = iteration.isMultiple(of: 2) ? "B" : "A"
            let paths = (0..<count).map { "\($0).md" }
            for path in paths {
                let alias = path == "0.md" && target == "B" ? "---\naliases: [Current]\n---\n" : ""
                let text = "\(alias)# Revised \(path)\n\n#after/group\(iteration) [link](\(target).md)\n\n- [ ] Print [photo](image.jpg)"
                let file = try writeUTF8(text, to: path, in: library.rootURL, atomic: count == 100)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1_700_000_000 + iteration))],
                                                      ofItemAtPath: file.path)
            }
            let current = try await scanner.scanSnapshot(for: library).get()
            let diff = LibraryReconciler.reconcile(previous: previous, current: current)
            try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
            #expect(rows.withLock { $0 } == [count])
            #expect(reads.withLock { $0.sorted() } == paths.sorted())
            rows.withLock { $0.removeAll() }
            reads.withLock { $0.removeAll() }
            try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md", "0.md"])
            previous = current
        }
        let acrossChunks = (0..<513).map { "\($0).md" }
        let selected = try await index.indexedDocuments(for: library.id, paths: acrossChunks)
        #expect(Set(selected.keys) == Set(acrossChunks))
    }

    @Test(arguments: [false, true])
    func `two delayed snapshots keep the second edit targeted and read the latest bytes`(replacements: Bool) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let before = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: before)
        let rows = Mutex<[Int]>([])
        let reads = Mutex<[String]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        await index.observeSyncForTesting { event in
            if case .read(let path) = event { reads.withLock { $0.append(path) } }
        }
        try writeUTF8("Revised A", to: "A.md", in: library.rootURL)
        let a = try await scanner.scanSnapshot(for: library, reusing: replacements ? .replacement(before, path: "A.md") : nil).get()
        try writeUTF8("Revised B", to: "B.md", in: library.rootURL)
        let b = try await scanner.scanSnapshot(for: library, reusing: replacements ? .replacement(a, path: "B.md") : nil).get()
        try writeUTF8("Newest revision #after", to: "B.md", in: library.rootURL)
        for (previous, current) in [(before, a), (a, b)] {
            let diff = LibraryReconciler.reconcile(previous: previous, current: current)
            #expect(diff.isReplacement == replacements)
            try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        }
        #expect(rows.withLock { $0 } == [1, 1])
        #expect(reads.withLock { $0 } == ["A.md", "B.md"])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test(arguments: [false, true])
    func `skipping invalid UTF8 preserves other files' batch eligibility and checks each affected row`(rebuild: Bool) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        try Data([0xFF, 0xFE]).write(to: library.rootURL.appendingPathComponent("Invalid.md"))
        let scanner = LibrarySnapshotScanner()
        let initial = try await scanner.scanSnapshot(for: library).get()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        if rebuild {
            _ = try await coordinator.rebuild(libraries: [library])
        } else {
            _ = try await index.syncLibrary(library, snapshot: initial)
        }
        #expect(initial.documents.count == 31)
        #expect(try await index.documentCount() == 30)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        var previous = initial
        for path in ["0.md", "1.md", "Invalid.md", "2.md"] {
            try writeUTF8("Revised \(path) #after", to: path, in: library.rootURL)
            let current = try await scanner.scanSnapshot(for: library).get()
            try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciler.reconcile(previous: previous, current: current),
                                              forceFullSync: false, snapshot: current)
            previous = current
        }
        // An independent rebuild must first rejoin the scanner's inventory. After that,
        // only editing the previously skipped file finds a missing row and requires discovery.
        #expect(rows.withLock { $0 } == [rebuild ? 30 : 1, 1, 0, 30, 1])
        #expect(try await index.documentCount() == 31)
        try await checkAgainstRebuild(index, library: library, targets: ["0.md", "A.md"])
    }

    @Test func `a missing replacement generation catches up with disk before the next patch`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        var previous = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: previous)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        for path in ["0.md", "1.md", "2.md"] {
            try writeUTF8("Revised \(path) #after [new](B.md)", to: path, in: library.rootURL)
            let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: path)).get()
            let diff = LibraryReconciler.reconcile(previous: previous, current: current)
            try #require(diff.isReplacement)
            if path != "0.md" {
                try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
            }
            previous = current
        }
        #expect(rows.withLock { $0 } == [30, 1])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test func `a replacement captured after an independent rebuild cannot delete a newly discovered note`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let original = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: original)
        try writeUTF8("Independent addition #after [link](B.md)", to: "X.md", in: library.rootURL)
        _ = try await coordinator.rebuild(libraries: [library])
        try writeUTF8("Revised A [new](X.md)", to: "A.md", in: library.rootURL)
        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(original, path: "A.md")).get()
        let diff = LibraryReconciler.reconcile(previous: original, current: current)
        try #require(diff.isReplacement && current.documents.count == 30)
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        #expect(try await index.documentCount() == 31)
        // A direct full sync with the same stale membership must be safe too.
        _ = try await index.syncLibrary(library, snapshot: current)
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md", "X.md"])
    }

    @Test(arguments: [false, true])
    func `an edit after a rebuild verifies names even when the scanner saw no rename`(pathOnlyFirst: Bool) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let before = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: before)
        let original = library.rootURL.appendingPathComponent("0.md")
        let temporary = library.rootURL.appendingPathComponent("Temporary.md")
        try FileManager.default.moveItem(at: original, to: temporary)
        _ = try await coordinator.rebuild(libraries: [library])
        try FileManager.default.moveItem(at: temporary, to: original)
        try writeUTF8("Revised #after [report](0.md)", to: "A.md", in: library.rootURL)
        let edited = try await scanner.scanSnapshot(for: library).get()
        let diff = LibraryReconciler.reconcile(previous: before, current: edited)
        let unbound = LibraryReconciliation(libraryID: library.id, modified: [DocumentID(libraryID: library.id, relativePath: "A.md")])
        try #require(diff == unbound)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        if pathOnlyFirst {
            try await coordinator.enqueueSync(for: library, reconciliation: unbound, forceFullSync: false, snapshot: edited)
            #expect(rows.withLock { $0 } == [1])
            #expect(await index.synchronizedLibraries[library.id]?.generation == nil)
        }
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: edited)
        #expect(rows.withLock { $0 } == (pathOnlyFirst ? [1, 30] : [30]))
        let targets = ["0.md", "Temporary.md", "A.md", "B.md"]
        try await checkAgainstRebuild(index, library: library, targets: targets)

        try writeUTF8("Revised B [report](0.md)", to: "B.md", in: library.rootURL)
        let next = try await scanner.scanSnapshot(for: library, reusing: .replacement(edited, path: "B.md")).get()
        let patch = LibraryReconciler.reconcile(previous: edited, current: next)
        try #require(patch.isReplacement)
        try await coordinator.enqueueSync(for: library, reconciliation: patch, forceFullSync: false, snapshot: next)
        #expect(rows.withLock { $0 } == (pathOnlyFirst ? [1, 30, 1] : [30, 1]))
        try await checkAgainstRebuild(index, library: library, targets: targets)
    }

    @Test(arguments: [false, true])
    func `an empty folder advances only a continuous scanner generation without indexing documents`(skipEdit: Bool) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let before = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: before)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        var previous = before
        if skipEdit {
            try writeUTF8("Missed #after [B](B.md)", to: "A.md", in: library.rootURL)
            previous = try await scanner.scanSnapshot(for: library).get()
        }
        try FileManager.default.createDirectory(at: library.rootURL.appendingPathComponent("Empty"), withIntermediateDirectories: false)
        var folder = try await scanner.scanSnapshot(for: library).get()
        let diff = LibraryReconciler.reconcile(previous: previous, current: folder)
        try #require(diff.isEmpty)
        let published = folder.prepareForPublication(after: previous, changes: diff)
        try #require(published)
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: folder)
        #expect(rows.withLock { $0.isEmpty })
        let generation = await index.synchronizedLibraries[library.id]?.generation
        #expect(generation === (skipEdit ? before : folder).inventoryGeneration)

        try writeUTF8("Revised B [A](A.md)", to: "B.md", in: library.rootURL)
        let next = try await scanner.scanSnapshot(for: library, reusing: .replacement(folder, path: "B.md")).get()
        let patch = LibraryReconciler.reconcile(previous: folder, current: next)
        try #require(patch.isReplacement)
        try await coordinator.enqueueSync(for: library, reconciliation: patch, forceFullSync: false, snapshot: next)
        #expect(rows.withLock { $0 } == [skipEdit ? 30 : 1])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test func `a rolled back rebuild keeps coverage until the committed replacement can be confirmed`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        var library = try seed(workspace)
        library.pendingCollectionIndex = UUID()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let before = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: before)
        let revisions = try await index.indexedRevisions(for: library.id)
        #expect(await index.hasIndexedReplacement(library))
        // Confirming the replacement has to wait behind this actor transaction.
        let connection = try SearchDatabase(url: index.databaseURL)
        try connection.run("CREATE TRIGGER fail_rebuild BEFORE DELETE ON documents BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        await #expect(throws: SearchDatabaseError.self) { try await index.rebuild(libraries: [library]) }
        await #expect(throws: SearchDatabaseError.self) { try await index.delete(libraryID: library.id, relativePath: "A.md") }
        #expect(try await index.indexedRevisions(for: library.id) == revisions)
        #expect(await index.hasIndexedReplacement(library))
        let generation = await index.synchronizedLibraries[library.id]?.generation
        #expect(generation === before.inventoryGeneration)
        try connection.run("DROP TRIGGER fail_rebuild")
        try await index.reset()
        #expect(await !index.hasIndexedReplacement(library))
    }

    @Test func `an empty scan cannot certify a replacement or another scope`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let before = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: before)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        let current = try await scanner.scanSnapshot(for: library).get()
        let diff = LibraryReconciler.reconcile(previous: before, current: current)
        var replacement = library
        replacement.pendingCollectionIndex = UUID()
        try await coordinator.enqueueSync(for: replacement, reconciliation: diff, forceFullSync: false, snapshot: current)
        #expect(await !index.hasIndexedReplacement(replacement))
        var excluded = library
        excluded.exclusions.append("A.md")
        try await coordinator.enqueueSync(for: excluded, reconciliation: diff, forceFullSync: false, snapshot: current)
        var otherRoot = library
        otherRoot.rootPath = workspace.path
        try await coordinator.enqueueSync(for: otherRoot, reconciliation: diff, forceFullSync: false, snapshot: current)
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: before)

        // Cancellation must not promote a queued folder notification to a full
        // sync that could certify the replacement after the rebuild was aborted.
        await coordinator.setHooks(onRebuildDidStart: { [replacement] in
            do {
                try await coordinator.enqueueSync(for: replacement, reconciliation: diff, forceFullSync: false, snapshot: current)
            } catch { Issue.record(error) }
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let rebuild = Task { try await coordinator.rebuild(libraries: [library]) }
        await #expect(throws: CancellationError.self) { try await rebuild.value }
        await coordinator.setHooks()
        #expect(await !coordinator.hasPendingWork())
        #expect(await !index.hasIndexedReplacement(replacement))
        #expect(rows.withLock { $0.isEmpty })
        let generation = await index.synchronizedLibraries[library.id]?.generation
        #expect(generation === before.inventoryGeneration)
    }

    @Test func `verified addition rename and removal repair unchanged referrers with targeted transactions`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        try writeUTF8("[New](New.md) [Moved](Moved) [[Current]]", to: "Referrer.md", in: library.rootURL)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        var previous = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: previous)
        let rows = Mutex<[Int]>([])
        let reads = Mutex<[String]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        await index.observeSyncForTesting { event in
            if case .read(let path) = event { reads.withLock { $0.append(path) } }
        }
        let added = library.rootURL.appendingPathComponent("New.md")
        let moved = library.rootURL.appendingPathComponent("Moved.md")
        for step in 0...2 {
            switch step {
            case 0: try writeUTF8("---\naliases: [Current]\n---\nRevised #after [item](B.md)", to: "New.md", in: library.rootURL)
            case 1: try FileManager.default.moveItem(at: added, to: moved)
            default: try FileManager.default.removeItem(at: moved)
            }
            let current = try await scanner.scanSnapshot(for: library).get()
            let changes = LibraryReconciler.reconcile(previous: previous, current: current)
            try await coordinator.enqueueSync(for: library, reconciliation: changes, forceFullSync: false, snapshot: current)
            try await checkAgainstRebuild(index, library: library, targets: ["New.md", "Moved.md", "B.md"])
            previous = current
        }
        #expect(rows.withLock { $0 } == [0, 1, 1])
        #expect(reads.withLock { $0 } == ["New.md", "Moved.md"])
    }

    @Test func `an error refreshing an unchanged backlink rolls back the added document and tags`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        try writeUTF8("[Future](New.md)", to: "Referrer.md", in: library.rootURL)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let baseline = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: baseline)
        let tags = try await index.tagDocuments(in: [library])
        let db = try SearchDatabase(url: index.databaseURL)
        try db.run("""
        CREATE TRIGGER abort_refresh BEFORE INSERT ON links WHEN new.target = 'New.md'
        BEGIN SELECT RAISE(ABORT, 'backlink refresh failed'); END
        """)
        try writeUTF8("New note #after [linked](A.md)", to: "New.md", in: library.rootURL)
        let current = try await scanner.scanSnapshot(for: library).get()
        let diff = LibraryReconciler.reconcile(previous: baseline, current: current)
        await #expect(throws: SearchDatabaseError.self) {
            try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        }
        let reopened = try SearchIndex(databaseURL: index.databaseURL)
        #expect(try await reopened.indexedRevision(libraryID: library.id, relativePath: "New.md") == nil)
        #expect(try await reopened.tagDocuments(in: [library]) == tags)
        #expect(try await reopened.backlinks(libraryID: library.id, relativePath: "New.md", in: [library]).isEmpty)
        try db.run("DROP TRIGGER abort_refresh")
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        try await checkAgainstRebuild(index, library: library, targets: ["New.md", "A.md"])
    }

    @Test func `a deleted path reused while applying a rename is rediscovered before committing`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let before = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: before)
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent("0.md"), to: library.rootURL.appendingPathComponent("Moved.md"))
        let current = try await scanner.scanSnapshot(for: library).get()
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in
            rows.withLock { $0.append(count) }
            if count == 1 {
                do { try writeUTF8("New occupant #after [link](B.md)", to: "0.md", in: library.rootURL) }
                catch { Issue.record(error) }
            }
        }
        let diff = LibraryReconciler.reconcile(previous: before, current: current)
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        #expect(rows.withLock { $0 } == [1, 30])
        try await checkAgainstRebuild(index, library: library, targets: ["0.md", "Moved.md", "A.md", "B.md"])
    }

    @Test(arguments: [false, true])
    func `a missed rename cannot hide behind an unchanged inventory count`(rebuild: Bool) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let baseline = try await scanner.scanSnapshot(for: library).get()
        if rebuild {
            _ = try await coordinator.rebuild(libraries: [library])
        } else {
            _ = try await index.syncLibrary(library, snapshot: baseline)
        }
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent("0.md"), to: library.rootURL.appendingPathComponent("Skipped.md"))
        let skipped = try await scanner.scanSnapshot(for: library).get()
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent("1.md"), to: library.rootURL.appendingPathComponent("Seen.md"))
        let current = try await scanner.scanSnapshot(for: library).get()
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        let changes = LibraryReconciler.reconcile(previous: skipped, current: current)
        try await coordinator.enqueueSync(for: library, reconciliation: changes, forceFullSync: false, snapshot: current)
        #expect(rows.withLock { $0 } == [30])
        try await checkAgainstRebuild(index, library: library, targets: ["0.md", "Skipped.md", "Seen.md", "A.md"])
    }

    @Test func `verified replacements retain generation coverage without passing the inventory`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        var previous = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: previous)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        for path in ["0.md", "1.md", "2.md"] {
            try writeUTF8("Revised \(path) [B](B.md)", to: path, in: library.rootURL)
            let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: path)).get()
            let diff = LibraryReconciler.reconcile(previous: previous, current: current)
            try #require(diff.isReplacement)
            try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false,
                                              snapshot: path == "2.md" ? current : nil)
            previous = current
        }
        #expect(rows.withLock { $0 } == [1, 1, 1])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test func `a small inventory and a structural rename chain use full membership and repair backlinks`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace, count: 120)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let before = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: before)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        for number in 0..<21 {
            try writeUTF8("Revised #after [future](C.md) [now](B.md)", to: "\(number).md", in: library.rootURL, atomic: false)
        }
        let edited = try await scanner.scanSnapshot(for: library).get()
        try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciler.reconcile(previous: before, current: edited),
                                          forceFullSync: false, snapshot: edited)
        #expect(rows.withLock { $0 } == [120])
        for (old, new) in [("B.md", "C.md"), ("A.md", "B.md")] {
            try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(old), to: library.rootURL.appendingPathComponent(new))
        }
        let moved = try await scanner.scanSnapshot(for: library).get()
        let diff = LibraryReconciler.reconcile(previous: edited, current: moved)
        #expect(diff.renamed.count == 2)
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: moved)
        #expect(rows.withLock { $0 } == [120, 120])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md", "C.md"])
    }

    @Test func `restored times and touched notes are verified even without write counters`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner(readWriteGeneration: { _ in nil })
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let previous = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: previous)
        let file = library.rootURL.appendingPathComponent("A.md")
        var old = stat()
        try #require(lstat(file.path, &old) == 0)
        try writeUTF8("Omega", to: "A.md", in: library.rootURL, atomic: false)
        var times = [old.st_atimespec, old.st_mtimespec]
        try #require(utimensat(AT_FDCWD, file.path, &times, 0) == 0)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                              ofItemAtPath: library.rootURL.appendingPathComponent("B.md").path)
        let current = try await scanner.scanSnapshot(for: library).get()
        let diff = LibraryReconciler.reconcile(previous: previous, current: current)
        #expect(diff.modified.map(\.relativePath) == ["A.md"])
        #expect(diff.modificationDateChanged.map(\.relativePath) == ["B.md"])
        let rows = Mutex<[Int]>([])
        let hashes = Mutex<[String]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        await index.observeSyncForTesting { event in
            if case .hash(let path) = event { hashes.withLock { $0.append(path) } }
        }
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        #expect(rows.withLock { $0 } == [2])
        #expect(hashes.withLock { $0.sorted() } == ["A.md", "B.md"])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test func `mid batch cancellation and SQLite errors roll back every replacement and repair the next gap`() async throws {
        for cancel in [false, true] {
            let workspace = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let library = try seed(workspace)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
            _ = try await index.syncLibrary(library)
            let before = try await index.indexedRevisions(for: library.id)
            let tags = try await index.tagDocuments(in: [library])
            let links = try await index.backlinks(libraryID: library.id, relativePath: "A.md", in: [library])
            let rows = Mutex<[Int]>([])
            await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
            for path in ["0.md", "1.md"] {
                try writeUTF8("Revised #after [new link](B.md)", to: path, in: library.rootURL)
            }
            let db = try SearchDatabase(url: index.databaseURL)
            if cancel {
                // Two inputs use the serial preparation path. The first replacement has been written.
                await index.observeSyncForTesting { event in
                    if event == .read("1.md") { withUnsafeCurrentTask { $0?.cancel() } }
                }
            } else {
                try db.run("""
                CREATE TRIGGER abort_second BEFORE INSERT ON documents WHEN new.path = '1.md'
                BEGIN SELECT RAISE(ABORT, 'second replacement failed'); END
                """)
            }
            let ids = ["0.md", "1.md"].map { DocumentID(libraryID: library.id, relativePath: $0) }
            let attempt = Task {
                try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciliation(libraryID: library.id, modified: ids),
                                                  forceFullSync: false)
            }
            do {
                try await attempt.value
                Issue.record("Expected an interrupted batch")
            } catch LibraryScanError.cancelled where cancel {
                await index.observeSyncForTesting { _ in }
            } catch is SearchDatabaseError where !cancel {
                try db.run("DROP TRIGGER abort_second")
            }
            #expect(rows.withLock { $0 } == [2])
            #expect(await !coordinator.hasPendingWork())
            let reopened = try SearchIndex(databaseURL: index.databaseURL)
            #expect(try await reopened.indexedRevisions(for: library.id) == before)
            #expect(try await reopened.tagDocuments(in: [library]) == tags)
            #expect(try await reopened.backlinks(libraryID: library.id, relativePath: "A.md", in: [library]) == links)
            #expect(try await reopened.search("Revised", in: [library]).isEmpty)
            // The next edit does not mention the two rolled-back paths.
            try writeUTF8("Third edit", to: "2.md", in: library.rootURL)
            let next = LibraryReconciliation(libraryID: library.id, modified: [DocumentID(libraryID: library.id, relativePath: "2.md")])
            try await coordinator.enqueueSync(for: library, reconciliation: next, forceFullSync: false)
            #expect(rows.withLock { $0 } == [2, 30])
            try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
        }
    }

    @Test func `a file replaced while preparing a different document is rechecked before committing`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        _ = try await index.syncLibrary(library)
        let rows = Mutex<[Int]>([])
        let injected = Mutex(false)
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        await index.observeSyncForTesting { event in
            guard event == .read("1.md"), injected.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
            do {
                try writeUTF8("Revised #final [now](B.md)", to: "0.md", in: library.rootURL)
            } catch { Issue.record(error) }
        }
        let ids = ["0.md", "1.md"].map { DocumentID(libraryID: library.id, relativePath: $0) }
        for id in ids { try writeUTF8("Middle revision", to: id.relativePath, in: library.rootURL) }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciliation(libraryID: library.id, modified: ids),
                                          forceFullSync: false, snapshot: snapshot)
        #expect(rows.withLock { $0 } == [2, 2])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test(arguments: [false, true])
    func `a second race or a move from another name requires discovery`(move: Bool) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        _ = try await index.syncLibrary(library)
        let rows = Mutex<[Int]>([])
        let attempt = Mutex(0)
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        await index.observeSyncForTesting { event in
            guard event == .read("1.md") else { return }
            let n = attempt.withLock { $0 += 1; return $0 }
            do {
                if move, n == 1 {
                    let target = library.rootURL.appendingPathComponent("0.md")
                    try FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent("2.md"), to: target)
                } else if !move, n <= 2 {
                    try writeUTF8("Revision \(n) [link](B.md)", to: "0.md", in: library.rootURL)
                }
            } catch { Issue.record(error) }
        }
        let ids = ["0.md", "1.md"].map { DocumentID(libraryID: library.id, relativePath: $0) }
        for id in ids { try writeUTF8("Intermediate", to: id.relativePath, in: library.rootURL) }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciliation(libraryID: library.id, modified: ids),
                                          forceFullSync: false, snapshot: snapshot)
        #expect(rows.withLock { $0 } == (move ? [2, 30] : [2, 2, 30]))
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md", "0.md", "2.md"])
    }

    @Test func `a new parent folder at the same path requires discovery of all its children`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let group = library.rootURL.appendingPathComponent("Reports")
        let id = DocumentID(libraryID: library.id, relativePath: "Reports/First.md")
        try writeUTF8("Original", to: id.relativePath, in: library.rootURL)
        try writeUTF8("To remove", to: "Gone.md", in: group)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        _ = try await index.syncLibrary(library)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
        let diff = LibraryReconciliation(libraryID: library.id, modified: [id])
        let scanner = LibrarySnapshotScanner()

        try writeUTF8("First revision [report](../A.md)", to: id.relativePath, in: library.rootURL)
        let first = try await scanner.scanSnapshot(for: library).get()
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: first)
        #expect(rows.withLock { $0 } == [1])
        try writeUTF8("Scanned", to: id.relativePath, in: library.rootURL)
        let second = try await scanner.scanSnapshot(for: library).get()
        try FileManager.default.moveItem(at: group, to: workspace.appendingPathComponent("Old"))
        try writeUTF8("Revised [new](../B.md)", to: id.relativePath, in: library.rootURL)
        try writeUTF8("New sibling", to: "New.md", in: group)
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: second)
        #expect(rows.withLock { $0 } == [1, 32])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test func `a replaced root during a batch cannot take over the old library`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        _ = try await index.syncLibrary(library)
        let before = try await index.indexedRevisions(for: library.id)
        let ids = ["0.md", "1.md"].map { DocumentID(libraryID: library.id, relativePath: $0) }
        for id in ids { try writeUTF8("Middle revision", to: id.relativePath, in: library.rootURL) }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        await index.observeSyncForTesting { event in
            guard event == .read("1.md") else { return }
            do {
                try FileManager.default.moveItem(at: library.rootURL, to: workspace.appendingPathComponent("Old"))
                try writeUTF8("Wrong library", to: "0.md", in: library.rootURL)
            } catch { Issue.record(error) }
        }
        await #expect(throws: LibraryScanError.folderUnavailable(library.rootPath)) {
            try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciliation(libraryID: library.id, modified: ids),
                                              forceFullSync: false, snapshot: snapshot)
        }
        #expect(try await index.indexedRevisions(for: library.id) == before)
    }

    @Test func `an initial snapshot cannot delete a newer row after direct writes or reopening`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        _ = try await index.syncLibrary(library, snapshot: snapshot)
        try writeUTF8("New note #after [linked](A.md)", to: "New.md", in: library.rootURL)
        _ = try await index.syncDocument(relativePath: "New.md", in: library)
        for connection in [index, try SearchIndex(databaseURL: index.databaseURL)] {
            let summary = try await connection.syncLibrary(library, snapshot: snapshot)
            #expect(summary.deletedCount == 0)
            #expect(summary.totalIndexedInLibrary == 31)
            try await checkAgainstRebuild(connection, library: library, targets: ["New.md", "A.md"])
        }
    }

    @Test(arguments: [false, true])
    func `Unicode target changes refresh unchanged referrers and their excerpts`(direct: Bool) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let path = "Café/Résumé.md"
        let mixed = "Cafe\u{301}/Résume\u{301}.md"
        let file = try writeUTF8("Original", to: path, in: root)
        try writeUTF8("See [the plan](Caf%C3%A9/R%C3%A9sum%C3%A9.md).", to: "Index.md", in: root)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        _ = try await index.syncLibrary(library)
        let db = try SearchDatabase(url: index.databaseURL)
        func seedOldSpelling() throws {
            try db.run("UPDATE documents SET path = ? WHERE path <> 'Index.md'", [mixed])
            try db.run("UPDATE links SET target = ?", [mixed])
            try db.run("UPDATE link_candidates SET candidate_target = ?", [mixed])
        }
        func sync() async throws {
            if direct { try await index.syncDocument(relativePath: path, in: library) }
            else { _ = try await index.syncLibrary(library) }
        }
        func checkLinks() async throws {
            for spelling in [path, mixed] {
                let rows = try await index.backlinks(libraryID: library.id, relativePath: spelling, in: [library])
                #expect(rows.map(\.relativePath) == ["Index.md"])
                #expect(rows.first?.references.count == 1)
            }
        }
        try await checkLinks()
        try seedOldSpelling()
        try await sync()
        try await checkLinks()
        try seedOldSpelling()
        try FileManager.default.removeItem(at: file)
        try await sync()
        var remaining = -1
        try db.run("SELECT count(*) FROM links") { remaining = Int(SearchDatabase.int64($0, 0)) }
        #expect(remaining == 0)
        #expect(try await index.backlinks(libraryID: library.id, relativePath: path, in: [library]).isEmpty)
        try writeUTF8("Restored", to: path, in: root)
        try await sync()
        try await checkLinks()
    }

    @Test func `direct sync reconciles mixed Unicode spellings across path components`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let path = "Café/Résumé.md"
        let mixed = "Cafe\u{301}/Résume\u{301}.md"
        let file = try writeUTF8("Original", to: path, in: root)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        try await index.syncDocument(relativePath: path, in: library)
        let db = try SearchDatabase(url: index.databaseURL)
        try db.run("UPDATE documents SET path = ?", [mixed])
        try writeUTF8("Revised", to: path, in: root)
        try await index.syncDocument(relativePath: path, in: library)
        #expect(try await index.documentCount() == 1)
        #expect(try await index.search("Revised", in: [library]).count == 1)
        try db.run("UPDATE documents SET path = ?", [mixed])
        try FileManager.default.removeItem(at: file)
        try await index.syncDocument(relativePath: path, in: library)
        #expect(try await index.documentCount() == 0)
    }

    @Test func `an older snapshot cannot erase a newer addition and current exclusions win`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        var library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let original = try await scanner.scanSnapshot(for: library).get()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        try writeUTF8("Revised #after", to: "New.md", in: library.rootURL)
        _ = try await index.syncLibrary(library)
        let id = DocumentID(libraryID: library.id, relativePath: "0.md")
        try writeUTF8("Latest edit", to: id.relativePath, in: library.rootURL)
        let diff = LibraryReconciliation(libraryID: library.id, modified: [id])
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: original)
        #expect(try await index.indexedRevision(libraryID: library.id, relativePath: "New.md") == sha256("Revised #after"))
        #expect(try await index.indexedRevision(libraryID: library.id, relativePath: id.relativePath) == sha256("Latest edit"))
        let staleScope = try await scanner.scanSnapshot(for: library).get()
        library.exclusions.append("New.md")
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: staleScope)
        #expect(try await index.indexedRevision(libraryID: library.id, relativePath: "New.md") == nil)
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test func `a save after scanning indexes current dates for both changed and reverted content`() async throws {
        for full in [false, true] {
            let workspace = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let library = try seed(workspace)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
            _ = try await index.syncLibrary(library)
            let ids = ["0.md", "1.md"].map { DocumentID(libraryID: library.id, relativePath: $0) }
            for id in ids { try writeUTF8("Scanned", to: id.relativePath, in: library.rootURL) }
            let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            let updated = Date(timeIntervalSince1970: 1_500_000_000)
            for id in ids {
                let text = id == ids[0] ? "Before 0 #before [A](A.md)" : "Revised #after [B](B.md)"
                let file = try writeUTF8(text, to: id.relativePath, in: library.rootURL)
                try FileManager.default.setAttributes([.modificationDate: updated], ofItemAtPath: file.path)
            }
            let diff = LibraryReconciliation(libraryID: library.id, modified: ids)
            try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: full, snapshot: snapshot)
            let records = try await index.indexedDocuments(for: library.id)
            for id in ids { #expect(records[id.relativePath]?.modified == SQLiteBinding.seconds(updated)) }
            try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
        }
    }

    @Test func `hard links fall back to discovery without rereading unrelated notes`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let original = library.rootURL.appendingPathComponent("0.md")
        try FileManager.default.linkItem(at: original, to: library.rootURL.appendingPathComponent("Alias.md"))
        let scanner = LibrarySnapshotScanner()
        let before = try await scanner.scanSnapshot(for: library).get()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        _ = try await index.syncLibrary(library, snapshot: before)
        let handle = try FileHandle(forWritingTo: original)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("Revised #after [link](B.md)".utf8))
        try handle.close()
        let current = try await scanner.scanSnapshot(for: library).get()
        let activity = Mutex<[SearchIndex.SyncActivity]>([])
        await index.observeSyncForTesting { event in activity.withLock { $0.append(event) } }
        let diff = LibraryReconciliation(libraryID: library.id, modified: [DocumentID(libraryID: library.id, relativePath: "0.md")])
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        let events = activity.withLock { $0 }
        #expect(events.count == 2)
        #expect(events.contains(.read("0.md")) && events.contains(.read("Alias.md")))
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
    }

    @Test func `queued cloud inventory keeps only verifiable file revisions`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let drive = ICloudDrive(metadata: { url in
            ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == "Remote.md" ? .downloading : .local)
        }, startDownload: { _ in Issue.record("Indexing requested a cloud download") })
        try writeUTF8("Cloud placeholder", to: "Remote.md", in: library.rootURL)
        let activity = Mutex<[SearchIndex.SyncActivity]>([])
        await coordinator.setHooks(onRebuildDidScanDisk: {
            do {
                await index.observeSyncForTesting { event in activity.withLock { $0.append(event) } }
                try writeUTF8("Scanned", to: "A.md", in: library.rootURL)
                let snapshot = try await scanner.scanSnapshot(for: library).get()
                try #require(snapshot.isICloudDrive)
                let diff = LibraryReconciliation(libraryID: library.id, modified: [DocumentID(libraryID: library.id, relativePath: "A.md")])
                try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: snapshot)
                try writeUTF8("Latest", to: "A.md", in: library.rootURL)
                try writeUTF8("Path only", to: "B.md", in: library.rootURL)
                let next = LibraryReconciliation(libraryID: library.id, modified: [DocumentID(libraryID: library.id, relativePath: "B.md")])
                try await coordinator.enqueueSync(for: library, reconciliation: next, forceFullSync: false)
                try writeUTF8("New sibling", to: "New.md", in: library.rootURL)
            } catch { Issue.record(error) }
        })
        try await ICloudDrive.$current.withValue(drive) {
            _ = try await coordinator.rebuild(libraries: [library])
            await coordinator.setHooks()
            let events = activity.withLock { $0 }
            #expect(events.count == 6)
            for name in ["A.md", "B.md", "New.md"] { #expect(events.contains(.read(name)) && events.contains(.hash(name))) }
            #expect(try await index.indexedRevision(libraryID: library.id, relativePath: "Remote.md") == nil)
            try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
        }
    }

    @Test func `scan reuse respects the bytes of exclusion globs`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        var library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("Lagoon", to: "Café.md", in: root)
        let discovered = try LibraryFileSystem.scanLibrary(library).get()
        let spelling = try #require(discovered.first?.relativePath)
        let pattern = String(spelling.dropLast(2)) + "*"
        library.exclusions = [pattern]
        let scanner = LibrarySnapshotScanner()
        let before = try await scanner.scanSnapshot(for: library).get()
        try #require(before.documents.isEmpty)
        library.exclusions = [pattern.utf8.elementsEqual("Café.*".utf8) ? "Cafe\u{301}.*" : "Café.*"]
        try #require(library.exclusions == [pattern])
        let rescanned = try LibraryFileSystem.scanLibrary(library).get()
        try #require(rescanned.count == 1)
        #expect(!before.matchesExclusions(library.exclusions))
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        _ = try await index.syncLibrary(library, snapshot: before)
        #expect(try await index.search("Lagoon", in: [library]).count == 1)
    }

    @Test(arguments: [false, true])
    func `a change in Unicode path spelling cannot leave duplicate rows or miss a date update`(sameContent: Bool) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let file = try writeUTF8("Original", to: "Café.md", in: library.rootURL)
        let scanner = LibrarySnapshotScanner()
        let before = try await scanner.scanSnapshot(for: library).get()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        _ = try await index.syncLibrary(library, snapshot: before)
        let name = try #require(before.documents.keys.first { $0.relativePath == "Café.md" }?.relativePath)
        let alternate = name.utf8.elementsEqual("Café.md".utf8) ? "Cafe\u{301}.md" : "Café.md"
        #expect(name == alternate && !name.utf8.elementsEqual(alternate.utf8))
        // APFS resolves both spellings to one file, so set up the older SQLite
        // spelling directly to make the test independent of URL normalization.
        let db = try SearchDatabase(url: index.databaseURL)
        try db.run("UPDATE documents SET path = ? WHERE path = ?", [alternate, name])
        if !sameContent { try writeUTF8("Revised #after", to: name, in: library.rootURL) }
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let current = try await scanner.scanSnapshot(for: library).get()
        let diff = LibraryReconciler.reconcile(previous: before, current: current)
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        #expect(try await index.documentCount() == 31)
        #expect(try await index.indexedRevision(libraryID: library.id, relativePath: alternate) == nil)
        #expect(try await index.indexedRevision(libraryID: library.id, relativePath: name) == sha256(sameContent ? "Original" : "Revised #after"))
        let documents = try await index.indexedDocuments(for: library.id)
        #expect(documents[name]?.modified == SQLiteBinding.seconds(date))
        try await checkAgainstRebuild(index, library: library, targets: [name])

        try db.run("UPDATE documents SET path = ? WHERE path = ?", [alternate, name])
        try writeUTF8("Another edit", to: name, in: library.rootURL)
        _ = try await index.syncDocument(relativePath: name, in: library)
        #expect(try await index.documentCount() == 31)
        try FileManager.default.removeItem(at: file)
        _ = try await index.syncDocument(relativePath: alternate, in: library)
        #expect(try await index.documentCount() == 30)
    }

    @Test func `unknown membership or an untrusted path returns to discovery`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = try seed(workspace)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let id = DocumentID(libraryID: library.id, relativePath: "0.md")
        let diff = LibraryReconciliation(libraryID: library.id, modified: [id])
        // A cold, empty search database cannot be filled from a replacement alone.
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false)
        #expect(try await index.documentCount(for: library.id) == 30)
        let link = library.rootURL.appendingPathComponent(id.relativePath)
        let hidden = try writeUTF8("Private token", to: "Outside.md", in: workspace)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: hidden)
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false)
        #expect(try await index.documentCount(for: library.id) == 29)
        #expect(try await index.search("Private", in: [library]).isEmpty)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.linkItem(at: library.rootURL.appendingPathComponent("1.md"), to: link)
        let handle = try FileHandle(forWritingTo: link)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("Revised #after".utf8))
        try handle.close()
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false)
        #expect(try await index.search("Revised", in: [library]).count == 2)
        try await checkAgainstRebuild(index, library: library, targets: ["0.md", "A.md"])
    }
}
