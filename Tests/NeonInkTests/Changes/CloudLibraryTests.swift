import Foundation
@testable import NeonInkCore
import os
import Testing

struct CloudLibraryTests {
    private func fixture(_ paths: [String]) throws -> LibraryRecord {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        for path in paths {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("auroraborealis".utf8).write(to: url)
        }
        return LibraryRecord(displayName: "Field Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
    }

    private let drive = ICloudDrive(metadata: { url in
        let local = url.hasDirectoryPath || url.lastPathComponent == "Local.md"
        return ICloudMetadata(isUbiquitous: true, availability: local ? .local : .downloading)
    }, startDownload: { _ in Issue.record("Passive scans must never request downloads") })

    @Test func `replacement rechecks cloud availability before opening`() async throws {
        let library = try fixture(["Report.md", "Local.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let previous = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { path in
            #expect(path == "Local.md")
        })
        let transition = ICloudDrive(metadata: { url in
            if url.lastPathComponent == "Report.md" {
                return ICloudMetadata(isUbiquitous: true, availability: .downloading)
            }
            return ICloudMetadata(isUbiquitous: false, availability: .local)
        })
        let snapshot = try await ICloudDrive.$current.withValue(transition) {
            try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: "Report.md")).get()
        }
        #expect(snapshot.cloudDocuments.count == 1)
        #expect(snapshot.documents.count == 1)
        #expect(snapshot.isAwaitingContent(DocumentID(libraryID: library.id, relativePath: "Report.md")))
    }

    @Test func discovery() async throws {
        var library = try fixture(["Iceland/Local.md", "Iceland/.Lagoon.md.icloud", "Report.html", "Iceland/.Local.md.icloud",
                                   ".private.md", "build/Skip.md", "Iceland/.Skip.md.icloud", ".obsidian/Hidden.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        library.exclusions.append("Iceland/Skip.md")
        let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { path in
            #expect(path == "Iceland/Local.md")
        }, beforeHashForTesting: { path in
            #expect(path == "Iceland/Local.md")
        })
        let snapshot = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanSnapshot(for: library).get()
        }
        #expect(snapshot.isICloudDrive)
        #expect(snapshot.sortedItems.map(\.relativePath) == ["Iceland/Lagoon.md", "Iceland/Local.md", "Report.html"])
        #expect(snapshot.documents.count == 1 && snapshot.cloudDocuments.count == 2)
        #expect(snapshot.baseline.documents.count == 1)
        let tree = LibraryFileSystem.buildFolderTree(for: library.id, from: snapshot.sortedItems, folders: snapshot.folders)
        #expect(tree.map(\.documentCount) == [2])
        for query in ["Lagoon", "Iceland/Lagoon.md"] {
            let results = QuickOpenEngine.search(query: query, libraries: [library],
                                                 documentsByLibrary: [library.id: snapshot.sortedItems], scopeLibraryID: library.id)
            #expect(results.map(\.item.fileName) == ["Lagoon.md"])
            #expect(results.first?.item.isCloudOnly == true)
        }
    }

    @Test func `eviction and return`() async throws {
        let library = try fixture(["Report.md"])
        let base = library.rootURL
        defer { try? FileManager.default.removeItem(at: base) }
        let id = DocumentID(libraryID: library.id, relativePath: "Report.md")
        let monitor = LibraryChangeMonitor(eventSource: nil)
        let first = try await monitor.startMonitoring(library).get().snapshot
        let revision = try #require(first.documents[id]?.revision)
        let inbox = try ReviewInboxStore(storageDirectoryURL: base.appending(path: ".review"))
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: first))
        _ = try await inbox.markRead(documentID: id, expectedRevision: revision, sourceText: "auroraborealis")
        _ = try await inbox.applyReviewRequest(documentID: id, expectedRevision: revision)
        let remote = try await ICloudDrive.$current.withValue(drive) {
            try await monitor.rescan(libraryID: library.id, forceFullHash: false).get()
        }
        #expect(remote.reconciliation?.isEmpty == true)
        #expect(remote.reconciliation?.availabilityChanged == [id])
        #expect(remote.snapshot.documents.isEmpty)
        #expect(remote.snapshot.cloudDocuments[id] != nil)
        let summary = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: remote.snapshot))
        #expect(summary.deletedDocuments.isEmpty)
        let retained = await inbox.documentState(for: id)
        #expect(retained?.presence == .present)
        #expect(retained?.lastReadRevision == revision)
        #expect(retained?.inboxReason == .reviewRequested)
        let baseline = try JSONDecoder().decode(LibraryBaseline.self, from: JSONEncoder().encode(remote.snapshot.baseline))
        let restored = try await monitor.rescan(libraryID: library.id).get()
        #expect(restored.reconciliation?.isEmpty == true)
        #expect(restored.reconciliation?.availabilityChanged == [id])
        await monitor.shutdown()
        let scanner = LibrarySnapshotScanner()
        let cold = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanAndReconcile(library, against: first.baseline).get()
        }
        #expect(cold.reconciliation?.isEmpty == true)
        #expect(cold.snapshot.baseline == baseline)
        let url = base.appending(path: id.relativePath)
        try Data("edited".utf8).write(to: url)
        let changed = try await scanner.scanAndReconcile(library, against: baseline).get()
        #expect(changed.reconciliation?.modified == [id])
        #expect(changed.reconciliation?.added.isEmpty == true)
        try FileManager.default.removeItem(at: url)
        let removed = try await scanner.scanAndReconcile(library, against: baseline).get()
        #expect(removed.reconciliation?.removed == [id])
    }

    @Test func `search drops evicted content even with stale inventory`() async throws {
        let library = try fixture(["Local.md", "A.md", "B.md", "C.md", "D.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let index = try SearchIndex(databaseURL: library.rootURL.appending(path: ".index"))
        let first = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: first)
        let initial = try await index.search("auroraborealis", in: [library])
        #expect(initial.count == 5)
        try await ICloudDrive.$current.withValue(drive) {
            _ = try await index.syncLibrary(library, snapshot: first)
            let matches = try await index.search("auroraborealis", in: [library])
            #expect(matches.map(\.relativePath) == ["Local.md"])
            #expect(try await index.syncDocument(relativePath: "A.md", in: library) == false)
            // Check before rebuilding, which would drop a wrongly indexed row.
            let synced = try await index.search("auroraborealis", in: [library])
            #expect(synced.map(\.relativePath) == ["Local.md"])
            _ = try await index.rebuild(libraries: [library])
            let rebuilt = try await index.search("auroraborealis", in: [library])
            #expect(rebuilt.map(\.relativePath) == ["Local.md"])
        }
    }

    @Test func `unavailable provider and folder do not disconnect local files`() async throws {
        let library = try fixture(["Local.md", "Elsewhere.md", "Trips/Report.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let scanner = LibrarySnapshotScanner()
        let first = try await scanner.scanSnapshot(for: library).get()
        let drive = ICloudDrive { url in
            switch url.lastPathComponent {
            case "Trips": ICloudMetadata(isUbiquitous: true, availability: .cloudOnly)
            case "Elsewhere.md": ICloudMetadata(isUbiquitous: false, availability: .unavailable)
            default: ICloudMetadata(isUbiquitous: false, availability: .local)
            }
        }
        let deferred = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanAndReconcile(library, against: first).get()
        }
        #expect(deferred.reconciliation?.isEmpty == true)
        #expect(deferred.snapshot.cloudDocuments.isEmpty)
        #expect(deferred.snapshot.unlistedFolders == ["Trips"])
        #expect(deferred.snapshot.sortedItems.map(\.relativePath) == ["Elsewhere.md", "Local.md"])
        #expect(deferred.snapshot.documents.keys.map(\.relativePath) == ["Local.md"])
        let review = try ReviewInboxStore(storageDirectoryURL: library.rootURL.appending(path: ".review"))
        _ = try await review.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: first))
        let summary = try await review.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: deferred.snapshot))
        #expect(summary.deletedDocuments.isEmpty)
        let cold = try await scanner.scanAndReconcile(library, against: deferred.snapshot.baseline).get()
        #expect(cold.reconciliation?.isEmpty == true)
    }

    @Test func `cloud rename preserves history`() async throws {
        let library = try fixture(["Report.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let scanner = LibrarySnapshotScanner()
        let first = try await scanner.scanSnapshot(for: library).get()
        let old = DocumentID(libraryID: library.id, relativePath: "Report.md")
        let new = DocumentID(libraryID: library.id, relativePath: "Moved.md")
        let inbox = try ReviewInboxStore(storageDirectoryURL: library.rootURL.appending(path: ".review"))
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: first))
        let revision = try #require(first.documents[old]?.revision)
        _ = try await inbox.applyReviewRequest(documentID: old, expectedRevision: revision)
        let moved = try await ICloudDrive.$current.withValue(drive) {
            let offloaded = try await scanner.scanAndReconcile(library, against: first).get()
            _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: offloaded.snapshot))
            try FileManager.default.moveItem(at: library.rootURL.appending(path: old.relativePath),
                                             to: library.rootURL.appending(path: new.relativePath))
            return try await scanner.scanAndReconcile(library, against: offloaded.snapshot.baseline).get()
        }
        #expect(moved.reconciliation?.renamed == [old: new])
        #expect(moved.reconciliation?.removed.isEmpty == true)
        let summary = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
            from: moved.snapshot, reconciliation: moved.reconciliation
        ))
        #expect(summary.deletedDocuments.isEmpty)
        #expect(summary.renamedDocuments.map(\.to) == [new])
        let retained = await inbox.documentState(for: new)
        #expect(retained?.inboxReason == .reviewRequested)
        #expect(moved.snapshot.baseline.pendingPaths[new.relativePath]?.lastRevision == revision)
    }

    @Test func `first download and reinclusion`() async throws {
        let library = try fixture(["Guide.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let id = DocumentID(libraryID: library.id, relativePath: "Guide.md")
        let scanner = LibrarySnapshotScanner()
        let remote = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanSnapshot(for: library).get()
        }
        let inbox = try ReviewInboxStore(storageDirectoryURL: library.rootURL.appending(path: ".review"))
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: remote))
        let first = try await scanner.scanAndReconcile(library, against: remote.baseline).get()
        let summary = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
            from: first.snapshot, reconciliation: first.reconciliation
        ))
        #expect(summary.addedDocuments.isEmpty)
        let state = await inbox.documentState(for: id)
        #expect(state?.origin == .baseline)
        _ = try await inbox.reconcile(ReviewLibrarySnapshot(libraryID: library.id, documents: [], excludedDocumentIDs: [id]))
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: remote))
        let restored = await inbox.documentState(for: id)
        #expect(restored?.presence == .present)
    }

    @Test func `late eviction during hash`() async throws {
        let library = try fixture(["Local.md", "Remote.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let evicted = OSAllocatedUnfairLock(initialState: false)
        let drive = ICloudDrive { url in
            let remote = url.lastPathComponent == "Remote.md" && evicted.withLock { $0 }
            return ICloudMetadata(isUbiquitous: true, availability: remote ? .cloudOnly : .local)
        }
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
            guard path == "Remote.md" else { return }
            evicted.withLock { $0 = true }
            throw POSIXError(.EIO)
        })
        let scan = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanSnapshot(for: library).get()
        }
        #expect(scan.documents.keys.map(\.relativePath) == ["Local.md"])
        #expect(scan.cloudDocuments.keys.map(\.relativePath) == ["Remote.md"])
        let localError = await scanner.scanSnapshot(for: library)
        #expect(localError == .failure(.unreadable(library.rootURL.appending(path: "Remote.md").path)))
    }

    @Test func `move and change availability between scans`() async throws {
        let library = try fixture(["Draft.md", "Final.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let scanner = LibrarySnapshotScanner()
        let first = try await scanner.scanSnapshot(for: library).get()
        let inbox = try ReviewInboxStore(storageDirectoryURL: library.rootURL.appending(path: ".review"))
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: first))
        let draft = DocumentID(libraryID: library.id, relativePath: "Draft.md")
        let final = DocumentID(libraryID: library.id, relativePath: "Final.md")
        let revision = try #require(first.documents[draft]?.revision)
        _ = try await inbox.applyReviewRequest(documentID: draft, expectedRevision: revision)
        let from = library.rootURL.appending(path: draft.relativePath)
        let to = library.rootURL.appending(path: final.relativePath)
        try FileManager.default.removeItem(at: to)
        let deleted = try await scanner.scanSnapshot(for: library).get()
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: deleted))
        try FileManager.default.moveItem(at: from, to: to)
        let evicted = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanAndReconcile(library, against: deleted.baseline).get()
        }
        #expect(evicted.reconciliation?.renamed == [draft: final])
        #expect(evicted.reconciliation?.removed.isEmpty == true)
        let moved = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
            from: evicted.snapshot, reconciliation: evicted.reconciliation
        ))
        #expect(moved.renamedDocuments.map(\.to) == [final])
        let retained = await inbox.documentState(for: final)
        #expect(retained?.inboxReason == .reviewRequested)
        try FileManager.default.moveItem(at: to, to: from)
        let restored = try await scanner.scanAndReconcile(library, against: evicted.snapshot.baseline).get()
        #expect(restored.reconciliation?.renamed == [final: draft])
        #expect(restored.reconciliation?.removed.isEmpty == true)
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
            from: restored.snapshot, reconciliation: restored.reconciliation
        ))
        let returned = await inbox.documentState(for: draft)
        #expect(returned?.inboxReason == .reviewRequested)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [nil, "Note.md", "A"] as [String?], ["A", "B"])
    func `a visible file move takes precedence over its offloaded parent`(earlierOffload: String?, parent: String) async throws {
        let library = try fixture(["A/Note.md", "A/Other.md"])
        let root = library.rootURL
        defer { try? FileManager.default.removeItem(at: root) }
        func id(_ path: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: path) }
        let source = id("A/Note.md")
        let visible = id("C/Note.md")
        let replacement = id("\(parent)/Note.md")
        let sibling = id("\(parent)/Other.md")
        let monitor = LibraryChangeMonitor(eventSource: nil)
        let local = try await monitor.startMonitoring(library).get().snapshot
        func offload(_ name: String) async throws -> LibraryScanOutcome {
            let offline = ICloudDrive(metadata: { url in
                ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == name ? .cloudOnly : .local)
            }, startDownload: { _ in Issue.record("Monitoring must not download the folder") })
            return try await ICloudDrive.$current.withValue(offline) { try await monitor.rescan(libraryID: library.id).get() }
        }
        let before = if let earlierOffload {
            try await offload(earlierOffload).snapshot
        } else {
            local
        }

        try FileManager.default.createDirectory(at: root.appending(path: "C"), withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: root.appending(path: source.relativePath), to: root.appending(path: visible.relativePath))
        try Data("unrelated".utf8).write(to: root.appending(path: source.relativePath))
        if parent != "A" {
            try FileManager.default.moveItem(at: root.appending(path: "A"), to: root.appending(path: parent))
        }
        let result = try await offload(parent)
        var moves = [source: visible]
        if parent != "A" { moves[id("A/Other.md")] = sibling }
        #expect(result.reconciliation?.renamed == moves)
        #expect(result.reconciliation?.added.isEmpty == true)
        #expect(result.reconciliation?.removed.isEmpty == true)
        #expect(!result.snapshot.isAwaitingContent(replacement))
        #expect(result.snapshot.isAwaitingContent(sibling))

        var stream = await monitor.updates().makeAsyncIterator()
        let replay = await stream.next()
        let recovered = await replay?.event(after: before)
        #expect(recovered?.reconciliation?.renamed == moves)
        #expect(recovered?.snapshot?.isAwaitingContent(replacement) == false)
        if earlierOffload == "A" {
            let saved = try JSONDecoder().decode(LibraryBaseline.self, from: JSONEncoder().encode(before.baseline))
            let resumed = await replay?.event(after: nil, baseline: saved)
            #expect(resumed?.reconciliation?.renamed == moves)
        }
        let returned = try await monitor.rescan(libraryID: library.id).get()
        #expect(returned.reconciliation?.isEmpty == true)
        #expect(returned.reconciliation?.availabilityChanged.contains(replacement) == true)
        await monitor.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func `a lagging subscriber cannot adopt the replacement's pending folder move`() async throws {
        let library = try fixture(["A/Note.md"])
        let root = library.rootURL
        defer { try? FileManager.default.removeItem(at: root) }
        let original = DocumentID(libraryID: library.id, relativePath: "A/Note.md")
        let moved = DocumentID(libraryID: library.id, relativePath: "Moved.md")
        let replacement = DocumentID(libraryID: library.id, relativePath: "B/Note.md")
        let monitor = LibraryChangeMonitor(eventSource: nil)
        let before = try await monitor.startMonitoring(library).get().snapshot
        let profile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: profile) }
        let inbox = try ReviewInboxStore(storageDirectoryURL: profile)
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: before))
        _ = try await inbox.applyReviewRequest(documentID: original, expectedRevision: try #require(before.documents[original]?.revision))
        try FileManager.default.moveItem(at: root.appending(path: original.relativePath), to: root.appending(path: moved.relativePath))
        try Data("replacement".utf8).write(to: root.appending(path: original.relativePath))
        let missed = try await monitor.rescan(libraryID: library.id).get().snapshot
        let revision = try #require(missed.documents[original]?.revision)

        try FileManager.default.moveItem(at: root.appending(path: "A"), to: root.appending(path: "B"))
        let offline = ICloudDrive { url in
            ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == "B" ? .cloudOnly : .local)
        }
        let latest = try await ICloudDrive.$current.withValue(offline) { try await monitor.rescan(libraryID: library.id).get() }
        #expect(latest.reconciliation?.renamed == [original: replacement])
        var stream = await monitor.updates().makeAsyncIterator()
        let update = await stream.next()
        let recovered = await update?.event(after: before)
        #expect(recovered?.reconciliation?.renamed == [original: moved])
        #expect(recovered?.snapshot?.pendingPaths[replacement.relativePath]?.lastRevision == revision)
        let summary = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
            from: try #require(recovered?.snapshot), reconciliation: recovered?.reconciliation
        ))
        #expect(summary.renamedDocuments.map(\.to) == [moved])
        #expect(await inbox.documentState(for: moved)?.inboxReason == .reviewRequested)
        #expect(await inbox.documentState(for: replacement) == nil)
        await monitor.shutdown()
    }

    @Test func `an existing hard link does not prove a note left an offloaded folder`() async throws {
        let library = try fixture(["A/Note.md"])
        let root = library.rootURL
        defer { try? FileManager.default.removeItem(at: root) }
        let hidden = DocumentID(libraryID: library.id, relativePath: "A/Note.md")
        try FileManager.default.linkItem(at: root.appending(path: hidden.relativePath), to: root.appending(path: "Other.md"))
        let scanner = LibrarySnapshotScanner()
        let before = try await scanner.scanSnapshot(for: library).get()
        let offline = ICloudDrive { url in
            ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == "A" ? .cloudOnly : .local)
        }
        let result = try await ICloudDrive.$current.withValue(offline) { try await scanner.scanAndReconcile(library, against: before).get() }
        #expect(result.snapshot.isAwaitingContent(hidden))
        #expect(result.reconciliation?.isEmpty == true)
    }

    @Test func `unlisted folder moves`() async throws {
        let library = try fixture(["Trips/Note.md", "Local.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let scanner = LibrarySnapshotScanner()
        let first = try await scanner.scanSnapshot(for: library).get()
        let old = DocumentID(libraryID: library.id, relativePath: "Trips/Note.md")
        let new = DocumentID(libraryID: library.id, relativePath: "Travels/Note.md")
        let drive = ICloudDrive { url in
            let remote = ["Trips", "Travels"].contains(url.lastPathComponent)
            return ICloudMetadata(isUbiquitous: true, availability: remote ? .cloudOnly : .local)
        }
        let renamed = try await ICloudDrive.$current.withValue(drive) {
            let offloaded = try await scanner.scanAndReconcile(library, against: first).get()
            try FileManager.default.moveItem(at: library.rootURL.appending(path: "Trips"),
                                             to: library.rootURL.appending(path: "Travels"))
            return try await scanner.scanAndReconcile(library, against: offloaded.snapshot.baseline).get()
        }
        #expect(renamed.reconciliation?.renamed == [old: new])
        #expect(renamed.reconciliation?.removed.isEmpty == true)
        #expect(renamed.snapshot.isAwaitingContent(new))
        let returned = try await scanner.scanAndReconcile(library, against: renamed.snapshot).get()
        #expect(returned.reconciliation?.isEmpty == true)
    }

    @Test(arguments: ["Trips", ""]) func `first folder listing after launch`(folder: String) async throws {
        let library = try fixture(["Trips/Coast/Guide.md", "Trips Extra/Local.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let scanner = LibrarySnapshotScanner()
        let missing = folder.isEmpty ? library.rootURL.lastPathComponent : folder
        let offline = ICloudDrive(metadata: { url in
            ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == missing ? .cloudOnly : .local)
        }, startDownload: { _ in Issue.record("Must not request a folder download") })
        let first = try await ICloudDrive.$current.withValue(offline) {
            try await scanner.scanSnapshot(for: library).get()
        }
        #expect(first.unlistedFolders == [folder])
        #expect(first.documents.count == (folder.isEmpty ? 0 : 1))
        let baseline = try JSONDecoder().decode(LibraryBaseline.self, from: JSONEncoder().encode(first.baseline))
        #expect(baseline.unlistedFolders == [folder])
        let inbox = try ReviewInboxStore(storageDirectoryURL: library.rootURL.appending(path: ".review"))
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: first))
        let added = DocumentID(libraryID: library.id, relativePath: "Trips Extra/Added.md")
        try Data("New".utf8).write(to: library.rootURL.appending(path: added.relativePath))
        let restored = try await scanner.scanAndReconcile(library, against: baseline).get()
        let guide = DocumentID(libraryID: library.id, relativePath: "Trips/Coast/Guide.md")
        #expect(restored.reconciliation?.added == (folder.isEmpty ? [] : [added]))
        #expect(restored.reconciliation?.availabilityChanged.contains(guide) == true)
        let summary = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
            from: restored.snapshot, reconciliation: restored.reconciliation
        ))
        #expect(!summary.addedDocuments.contains(guide))
        let state = await inbox.documentState(for: guide)
        #expect(state?.origin == .baseline)
        #expect(restored.snapshot.baseline.unlistedFolders.isEmpty)
        _ = try await inbox.applyReviewRequest(documentID: guide, expectedRevision: try #require(state?.currentRevision))
        let evicted = try await ICloudDrive.$current.withValue(offline) {
            try await scanner.scanAndReconcile(library, against: restored.snapshot).get()
        }
        #expect(evicted.reconciliation?.isEmpty == true)
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: evicted.snapshot))
        let pending = await inbox.documentState(for: guide)
        #expect(pending?.inboxReason == .reviewRequested)
        try Data("Revised".utf8).write(to: library.rootURL.appending(path: guide.relativePath))
        let again = try await scanner.scanAndReconcile(library, against: evicted.snapshot.baseline).get()
        #expect(again.reconciliation?.modified == [guide])
        #expect(again.reconciliation?.added.isEmpty == true)
    }

    @Test(arguments: [false, true]) func `moves during first listing`(edited: Bool) async throws {
        let library = try fixture(["Trips/Known.md", "Outside.md"])
        defer { try? FileManager.default.removeItem(at: library.rootURL) }
        let scanner = LibrarySnapshotScanner()
        let first = try await scanner.scanSnapshot(for: library).get()
        let remote = ICloudDrive { url in
            ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == "Trips" ? .cloudOnly : .local)
        }
        let hidden = try await ICloudDrive.$current.withValue(remote) {
            try await scanner.scanAndReconcile(library, against: first).get()
        }
        let root = library.rootURL
        try FileManager.default.moveItem(at: root.appending(path: "Trips"), to: root.appending(path: "Travels"))
        try FileManager.default.moveItem(at: root.appending(path: "Outside.md"), to: root.appending(path: "Travels/Outside.md"))
        if edited { try Data("revised".utf8).write(to: root.appending(path: "Travels/Known.md")) }
        try Data("Unseen".utf8).write(to: root.appending(path: "Travels/Unseen.md"))
        let result = try await scanner.scanAndReconcile(library, against: hidden.snapshot.baseline).get()
        func id(_ path: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: path) }
        #expect(result.reconciliation?.renamed == [
            id("Outside.md"): id("Travels/Outside.md"), id("Trips/Known.md"): id("Travels/Known.md")
        ])
        #expect(result.reconciliation?.removed.isEmpty == true)
        #expect(result.reconciliation?.added.isEmpty == true)
        #expect(result.reconciliation?.modified == (edited ? [id("Travels/Known.md")] : []))
        #expect(result.reconciliation?.availabilityChanged.contains(id("Travels/Unseen.md")) == true)
    }
}
