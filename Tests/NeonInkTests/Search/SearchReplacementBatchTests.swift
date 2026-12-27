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
                #expect(SearchLibraryCoverage.prefersBatch(changes: count, documents: size, hasSnapshot: true))
                #expect(SearchLibraryCoverage.prefersBatch(changes: count, documents: size, hasSnapshot: false))
            }
        }
        #expect(!SearchLibraryCoverage.prefersBatch(changes: 21, documents: 120, hasSnapshot: true))
        #expect(SearchLibraryCoverage.prefersBatch(changes: 21, documents: 120, hasSnapshot: false))
        #expect(SearchLibraryCoverage.prefersBatch(changes: 21, documents: 120, hasSnapshot: true, limit: 128))
        #expect(!SearchLibraryCoverage.prefersBatch(changes: 21, documents: 50_000, hasSnapshot: true, limit: 20))
        #expect(!SearchLibraryCoverage.prefersBatch(changes: 100, documents: 120, hasSnapshot: false))
        #expect(!SearchLibraryCoverage.prefersBatch(changes: 1, documents: 0, hasSnapshot: true))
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
        #expect(rows.withLock { $0 } == [2, 30])
        try await checkAgainstRebuild(index, library: library, targets: ["A.md", "B.md"])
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
