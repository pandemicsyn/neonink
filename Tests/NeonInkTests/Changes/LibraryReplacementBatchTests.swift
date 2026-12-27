import Darwin
import Foundation
@testable import NeonInkCore
import Synchronization
import XCTest

final class LibraryReplacementBatchTests: XCTestCase {
    private struct Work {
        var roots = 0
        var discoveries = 0
        var opened: [String] = []
        var hashed: [String] = []
    }

    private func fixture(_ paths: [String]) throws -> LibraryRecord {
        let root = try makeAutoCleaningTempDirectory(prefix: "ReplacementBatch")
        for path in paths { try writeUTF8(path, to: path, in: root) }
        return LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
    }

    private func ids(_ paths: some Sequence<String>, in library: LibraryRecord) -> Set<DocumentID> {
        Set(paths.map { DocumentID(libraryID: library.id, relativePath: $0) })
    }

    private func assertMatchesDiscovery(
        _ snapshot: LibrarySnapshot, from previous: LibrarySnapshot, in library: LibraryRecord,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let full = try await LibrarySnapshotScanner().scanAndReconcile(library, against: previous).get()
        XCTAssertEqual(snapshot.documents, full.snapshot.documents, file: file, line: line)
        XCTAssertEqual(snapshot.folders, full.snapshot.folders, file: file, line: line)
        XCTAssertEqual(snapshot.folderIdentities, full.snapshot.folderIdentities, file: file, line: line)
        XCTAssertEqual(snapshot.baseline, full.snapshot.baseline, file: file, line: line)
        XCTAssertEqual(snapshot.identityCounts, full.snapshot.identityCounts, file: file, line: line)
        XCTAssertEqual(LibraryReconciler.reconcile(previous: previous, current: snapshot), full.reconciliation, file: file, line: line)
        XCTAssertNil(full.reconciliation?.verifiedReplacementIDs(from: previous, to: full.snapshot), file: file, line: line)
    }

    func testEditorAndWatcherBatchesVisitEachCandidateOnceAndMatchFullDiscovery() async throws {
        let paths = (0..<125).map { "Trips/Ísland/Note-\($0)." + ($0.isMultiple(of: 3) ? "html" : "md") }
        let library = try fixture(paths)
        let work = Mutex(Work())
        let scanner = LibrarySnapshotScanner(
            beforeOpenRootForTesting: { work.withLock { $0.roots += 1 } },
            afterDiscoveryForTesting: { work.withLock { $0.discoveries += 1 } },
            beforeOpenFileForTesting: { path in work.withLock { $0.opened.append(path) } },
            beforeHashForTesting: { path in work.withLock { $0.hashed.append(path) } }
        )
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .seconds(60)), scanner: scanner, deliverLiveEvents: false)
        var previous = try await monitor.startMonitoring(library).get().snapshot
        for count in [1, 2, 20, 21, 100] {
            let dirty = Set(paths.prefix(count))
            for (index, path) in paths.prefix(count).enumerated() {
                try writeUTF8("Revision \(count) of \(path)", to: path, in: library.rootURL, atomic: index.isMultiple(of: 2))
            }
            work.withLock { $0 = Work() }
            // Both sources report the first path. The watcher alone reports the last.
            await monitor.ingestForTesting(libraryID: library.id) { _, _ in .rescanPaths([paths[0], paths[count - 1]]) }
            let updated = try await monitor.reconcileEditorSave(
                libraryID: library.id, dirtyRelativePaths: Set(paths.prefix(max(1, count - 1)))
            ).get()
            let observed = work.withLock { $0 }
            XCTAssertEqual(observed.roots, 1)
            XCTAssertEqual(observed.discoveries, 0)
            XCTAssertEqual(observed.opened.sorted(), dirty.sorted())
            XCTAssertEqual(observed.hashed.sorted(), dirty.sorted())
            let changes = try XCTUnwrap(updated.reconciliation)
            let expected = ids(dirty, in: library)
            XCTAssertEqual(changes.verifiedReplacementIDs(from: previous, to: updated.snapshot), expected)
            XCTAssertEqual(Set(changes.modified), expected)
            XCTAssertEqual(updated.snapshot.scanStartedAt, previous.scanStartedAt)
            try await assertMatchesDiscovery(updated.snapshot, from: previous, in: library)
            previous = updated.snapshot
        }
        await monitor.shutdown()
    }

    func testCoverageIncludesMetadataAndEchoesAndRequiresBothExactGenerations() async throws {
        let paths = ["Edit.md", "Touch.md", "Same.html", "Echo.md"]
        let library = try fixture(paths)
        let scanner = LibrarySnapshotScanner()
        let previous = try await scanner.scanSnapshot(for: library).get()
        try writeUTF8("Revised", to: "Edit.md", in: library.rootURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)],
                                              ofItemAtPath: library.rootURL.appending(path: "Touch.md").path)
        let same = library.rootURL.appending(path: "Same.html")
        try Self.rewriteRestoringTime(same, text: "Same.html", atomic: true)
        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: Set(paths))).get()
        let changes = LibraryReconciler.reconcile(previous: previous, current: current)
        XCTAssertEqual(changes.verifiedReplacementIDs(from: previous, to: current), ids(paths, in: library))
        XCTAssertEqual(changes.modified.map(\.relativePath), ["Edit.md"])
        XCTAssertEqual(changes.modificationDateChanged.map(\.relativePath), ["Touch.md"])
        let full = LibraryReconciler.reconcile(baseline: previous.baseline, current: current)
        XCTAssertEqual(changes, full)
        XCTAssertTrue(changes.isReplacement)
        XCTAssertFalse(full.isReplacement)
        XCTAssertNil(full.verifiedReplacementIDs(from: previous, to: current))
        XCTAssertNil(changes.verifiedReplacementIDs(from: current, to: previous))

        func reconstructed(_ source: LibrarySnapshot) -> LibrarySnapshot {
            var copy = LibrarySnapshot(libraryID: source.libraryID, rootPath: source.rootPath, capturedAt: source.capturedAt,
                                       scanStartedAt: source.scanStartedAt, documents: source.documents, scannedRootIdentity: source.scannedRootIdentity)
            copy.scannedExclusions = source.scannedExclusions
            return copy
        }
        let oldCopy = reconstructed(previous)
        let newCopy = reconstructed(current)
        XCTAssertEqual(oldCopy, previous)
        XCTAssertEqual(newCopy, current)
        XCTAssertNil(changes.verifiedReplacementIDs(from: oldCopy, to: current))
        XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: newCopy))
        var mutated = current
        mutated.folders.insert("New")
        XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: mutated))
        var untrusted = changes
        untrusted.availabilityChanged = ids(["Same.html"], in: library)
        XCTAssertNil(untrusted.verifiedReplacementIDs(from: previous, to: current))

        var next = try await scanner.scanSnapshot(for: library, reusing: .replacement(current, path: "Echo.md")).get()
        let echo = LibraryReconciler.reconcile(previous: current, current: next)
        XCTAssertEqual(echo.verifiedReplacementIDs(from: current, to: next), ids(["Echo.md"], in: library))
        XCTAssertFalse(next.prepareForPublication(after: current, changes: echo))
        XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: next))
        XCTAssertNil(echo.verifiedReplacementIDs(from: previous, to: next))
        let missed = LibraryReconciler.reconcile(previous: previous, current: next)
        XCTAssertTrue(echo.isReplacement)
        XCTAssertFalse(missed.isReplacement)
        XCTAssertNil(missed.verifiedReplacementIDs(from: previous, to: next))
        XCTAssertEqual(missed, full)
    }

    func testAtomicReplacementsRefreshTheIdentityLookupBeforeSwapsAndOverwrites() async throws {
        let paths: Set<String> = ["A.md", "B.md"]
        let library = try fixture(["A.md", "B.md", "C.md", "Other.md"])
        let scanner = LibrarySnapshotScanner()
        let original = try await scanner.scanSnapshot(for: library).get()
        let a = try writeUTF8("one", to: "A.md", in: library.rootURL)
        let b = try writeUTF8("two", to: "B.md", in: library.rootURL)
        let saved = try await scanner.scanSnapshot(for: library, reusing: .replacement(original, paths: paths)).get()
        let changes = LibraryReconciler.reconcile(previous: original, current: saved)
        XCTAssertEqual(changes.verifiedReplacementIDs(from: original, to: saved), ids(paths, in: library))
        try await assertMatchesDiscovery(saved, from: original, in: library)

        let temporary = library.rootURL.appending(path: ".swap")
        try FileManager.default.moveItem(at: a, to: temporary)
        try FileManager.default.moveItem(at: b, to: a)
        try FileManager.default.moveItem(at: temporary, to: b)
        let swapped = try await scanner.scanSnapshot(for: library, reusing: .replacement(saved, paths: paths)).get()
        let swap = LibraryReconciler.reconcile(previous: saved, current: swapped)
        XCTAssertNil(swap.verifiedReplacementIDs(from: saved, to: swapped))
        XCTAssertEqual(Set(swap.renamed.keys), ids(paths, in: library))
        XCTAssertTrue(swap.modified.isEmpty)
        try await assertMatchesDiscovery(swapped, from: saved, in: library)

        // Neither reported path disappears, but C moves over B and B over A.
        try FileManager.default.removeItem(at: a)
        try FileManager.default.moveItem(at: b, to: a)
        try FileManager.default.moveItem(at: library.rootURL.appending(path: "C.md"), to: b)
        let moved = try await scanner.scanSnapshot(for: library, reusing: .replacement(swapped, paths: paths)).get()
        let chain = LibraryReconciler.reconcile(previous: swapped, current: moved)
        XCTAssertNil(chain.verifiedReplacementIDs(from: swapped, to: moved))
        XCTAssertEqual(Set(chain.renamed.keys), ids(["B.md", "C.md"], in: library))
        try await assertMatchesDiscovery(moved, from: swapped, in: library)
    }

    func testUnreportedRenameSourceOutsideTheBatchCannotBecomeAnOrdinaryEdit() async throws {
        let library = try fixture(["A.md", "B.md", "Source.md"])
        let scanner = LibrarySnapshotScanner()
        let previous = try await scanner.scanSnapshot(for: library).get()
        let source = library.rootURL.appending(path: "Source.md")
        let target = library.rootURL.appending(path: "A.md")
        try FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: source, to: target)
        try writeUTF8("new occupant", to: "Source.md", in: library.rootURL)
        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: ["A.md", "B.md"])).get()
        let changes = LibraryReconciler.reconcile(previous: previous, current: current)
        XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: current))
        XCTAssertEqual(changes.renamed[DocumentID(libraryID: library.id, relativePath: "Source.md")]?.relativePath, "A.md")
        XCTAssertEqual(changes.added.map(\.relativePath), ["Source.md"])
        try await assertMatchesDiscovery(current, from: previous, in: library)
    }

    func testUnreportedRenameDestinationAndNewOccupantRequireDiscovery() async throws {
        let library = try fixture(["A.md", "Other.md"])
        let scanner = LibrarySnapshotScanner()
        let previous = try await scanner.scanSnapshot(for: library).get()
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        try FileManager.default.moveItem(at: library.rootURL.appending(path: a.relativePath),
                                         to: library.rootURL.appending(path: b.relativePath))
        try writeUTF8("new occupant", to: a.relativePath, in: library.rootURL)

        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: a.relativePath)).get()
        let changes = LibraryReconciler.reconcile(previous: previous, current: current)
        XCTAssertFalse(changes.isReplacement)
        XCTAssertEqual(changes.renamed, [a: b])
        XCTAssertEqual(changes.added, [a])
        XCTAssertTrue(changes.modified.isEmpty)
        try await assertMatchesDiscovery(current, from: previous, in: library)
    }

    func testAtomicReplacementRequiresDefinitiveAbsenceOfTheOldInodeOnBothPasses() async throws {
        let library = try fixture(["A.md"])
        let previous = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let prior = try XCTUnwrap(previous.documents.values.first?.filesystemIdentity)
        try writeUTF8("new occupant", to: "A.md", in: library.rootURL)

        for statuses in [[EACCES], [ENOENT, ENOTSUP], [ENOENT, 0]] {
            let lookups = Mutex(0)
            let hashed = Mutex(false)
            let scanner = LibrarySnapshotScanner(beforeHashForTesting: { _ in
                hashed.withLock { $0 = true }
            }, fileIDStatus: { _, inode in
                XCTAssertEqual(inode, prior.fileNumber)
                let index = lookups.withLock { count in
                    defer { count += 1 }
                    return count
                }
                XCTAssertEqual(hashed.withLock { $0 }, index > 0)
                return index < statuses.count ? statuses[index] : EIO
            })
            let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: "A.md")).get()
            XCTAssertEqual(lookups.withLock { $0 }, statuses.count)
            XCTAssertNil(current.replacementIDs(from: previous))
            try await assertMatchesDiscovery(current, from: previous, in: library)
        }
    }

    func testReplacementKeepsTheDiscoveredUTF8SpellingForCanonicallyEquivalentEvents() async throws {
        let stored = "Cafe\u{301}.md"
        let reported = "Caf\u{e9}.md"
        let library = try fixture([stored])
        let scanner = LibrarySnapshotScanner()
        let previous = try await scanner.scanSnapshot(for: library).get()
        let original = try XCTUnwrap(previous.documents.values.first?.item.id.relativePath)
        XCTAssertTrue(original.utf8.elementsEqual(stored.utf8))
        XCTAssertFalse(original.utf8.elementsEqual(reported.utf8))
        try writeUTF8("edited", to: stored, in: library.rootURL)

        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: reported)).get()
        let changes = LibraryReconciler.reconcile(previous: previous, current: current)
        let replacements = try XCTUnwrap(changes.verifiedReplacementIDs(from: previous, to: current))
        XCTAssertTrue(try XCTUnwrap(current.documents.keys.first).relativePath.utf8.elementsEqual(original.utf8))
        XCTAssertTrue(try XCTUnwrap(current.documents.values.first).item.id.relativePath.utf8.elementsEqual(original.utf8))
        XCTAssertTrue(try XCTUnwrap(current.baseline.documents.keys.first).relativePath.utf8.elementsEqual(original.utf8))
        XCTAssertTrue(try XCTUnwrap(changes.modified.first).relativePath.utf8.elementsEqual(original.utf8))
        XCTAssertTrue(try XCTUnwrap(replacements.first).relativePath.utf8.elementsEqual(original.utf8))
        try await assertMatchesDiscovery(current, from: previous, in: library)
    }

    func testConcurrentLibrariesReserveDescriptorsTogetherAndReleaseAfterScanning() async throws {
        let paths = (0..<100).map { "Note-\($0).md" }
        let first = try fixture(paths)
        let second = try fixture(paths)
        let scanner = LibrarySnapshotScanner()
        let firstBaseline = try await scanner.scanSnapshot(for: first).get()
        let secondBaseline = try await scanner.scanSnapshot(for: second).get()
        for library in [first, second] {
            for path in paths { try writeUTF8("edited", to: path, in: library.rootURL, atomic: false) }
        }
        try writeUTF8("unreported", to: "Extra.md", in: second.rootURL)

        // Simulate 256 available slots without changing the test process's limits.
        let budget = LibrarySnapshotScanner.DescriptorBudget { 256 }
        let pinned = expectation(description: "The first library has all 100 leaves open")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let firstScanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
            if path == paths[0] {
                pinned.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        }, descriptorBudget: budget)
        let secondScanner = LibrarySnapshotScanner(descriptorBudget: budget)
        let dirty = Set(paths)
        let scanning = Task {
            await firstScanner.scanSnapshot(for: first, reusing: .replacement(firstBaseline, paths: dirty))
        }
        await fulfillment(of: [pinned], timeout: 5)
        let secondResult = await secondScanner.scanSnapshot(for: second, reusing: .replacement(secondBaseline, paths: dirty))
        release.signal()
        let verified = try await scanning.value.get()
        let discovered = try secondResult.get()
        XCTAssertEqual(verified.replacementIDs(from: firstBaseline), ids(paths, in: first))
        XCTAssertNil(discovered.replacementIDs(from: secondBaseline))
        XCTAssertEqual(LibraryReconciler.reconcile(previous: secondBaseline, current: discovered).added.map(\.relativePath), ["Extra.md"])
        try await assertMatchesDiscovery(discovered, from: secondBaseline, in: second)

        let retry = try await secondScanner.scanSnapshot(for: second, reusing: .replacement(discovered, paths: dirty)).get()
        XCTAssertEqual(retry.replacementIDs(from: discovered), ids(paths, in: second))
    }

    func testDifferentDeviceForADocumentOrEmptyFolderDisablesReplacementForTheLibrary() async throws {
        for testFolder in [false, true] {
            let library = try fixture(["A.md", "Other.md"])
            try FileManager.default.createDirectory(at: library.rootURL.appending(path: "Empty"), withIntermediateDirectories: false)
            let local = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            let other = DocumentID(libraryID: library.id, relativePath: "Other.md")
            let mounted = try XCTUnwrap(testFolder ? local.folderIdentities["Empty"]?.filesystemIdentity : local.documents[other]?.filesystemIdentity)
            let scanner = LibrarySnapshotScanner(discoveryDevice: { identity in
                identity == mounted ? identity.systemNumber &+ 1 : identity.systemNumber
            })
            let previous = try await scanner.scanSnapshot(for: library).get()
            XCTAssertNotNil(local.identityCounts)
            XCTAssertNil(previous.identityCounts)
            XCTAssertEqual(previous.documents, local.documents)
            XCTAssertEqual(previous.folderIdentities, local.folderIdentities)

            try writeUTF8("edited", to: "A.md", in: library.rootURL)
            try writeUTF8("unreported", to: "Extra.md", in: library.rootURL)
            let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: "A.md")).get()
            let changes = LibraryReconciler.reconcile(previous: previous, current: current)
            XCTAssertFalse(changes.isReplacement)
            XCTAssertEqual(changes.added.map(\.relativePath), ["Extra.md"])
            XCTAssertEqual(changes.modified.map(\.relativePath), ["A.md"])
            XCTAssertNil(current.identityCounts)
        }
    }

    func testIdenticalAtomicRewriteIsPublishedWithoutAContentEdit() async throws {
        let library = try fixture(["Same.md", "Echo.md"])
        let monitor = LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false)
        let previous = try await monitor.startMonitoring(library).get().snapshot
        let events = await monitor.events(for: library.id, replayLatest: false)
        try Self.rewriteRestoringTime(library.rootURL.appending(path: "Same.md"), text: "Same.md", atomic: true)
        let outcome = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["Same.md", "Echo.md"]).get()
        let changes = try XCTUnwrap(outcome.reconciliation)
        XCTAssertFalse(changes.hasChanges)
        XCTAssertTrue(changes.modificationDateChanged.isEmpty)
        XCTAssertEqual(changes.verifiedReplacementIDs(from: previous, to: outcome.snapshot), ids(["Same.md", "Echo.md"], in: library))
        await monitor.shutdown()
        var iterator = events.makeAsyncIterator()
        let published = await iterator.next()
        XCTAssertEqual(published, .updated(snapshot: outcome.snapshot, reconciliation: changes))
    }

    func testSilentEchoesKeepThePublishedPredecessorButEachResultIsDistinct() async throws {
        let library = try fixture(["A.md", "B.md"])
        let monitor = LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false)
        let initial = try await monitor.startMonitoring(library).get().snapshot
        func update(_ path: String) async throws -> LibraryScanOutcome {
            try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: [path]).get()
        }

        try writeUTF8("first", to: "A.md", in: library.rootURL)
        let published = try await update("A.md").snapshot
        let events = await monitor.events(for: library.id, replayLatest: false)
        let first = try await update("A.md")
        let second = try await update("B.md")
        let firstEcho = try XCTUnwrap(first.reconciliation)
        let secondEcho = try XCTUnwrap(second.reconciliation)
        XCTAssertNil(firstEcho.verifiedReplacementIDs(from: published, to: second.snapshot))
        XCTAssertNil(secondEcho.verifiedReplacementIDs(from: published, to: first.snapshot))
        XCTAssertNil(firstEcho.verifiedReplacementIDs(from: first.snapshot, to: first.snapshot))
        XCTAssertNil(firstEcho.verifiedReplacementIDs(from: second.snapshot, to: first.snapshot))

        try writeUTF8("second", to: "B.md", in: library.rootURL)
        let edited = try await update("B.md")
        let changes = try XCTUnwrap(edited.reconciliation)
        XCTAssertEqual(changes.verifiedReplacementIDs(from: published, to: edited.snapshot), ids(["B.md"], in: library))
        XCTAssertEqual(changes.verifiedReplacementIDs(from: second.snapshot, to: edited.snapshot), ids(["B.md"], in: library))
        XCTAssertNil(changes.verifiedReplacementIDs(from: initial, to: edited.snapshot))
        try await assertMatchesDiscovery(edited.snapshot, from: published, in: library)
        await monitor.shutdown()
        var iterator = events.makeAsyncIterator()
        let firstPublication = await iterator.next()
        XCTAssertEqual(firstPublication, .updated(snapshot: edited.snapshot, reconciliation: changes))
    }

    func testSilentDiscoveryKeepsThePublishedInventoryWithoutConferringReplacementCoverage() async throws {
        let library = try fixture(["A.md", "B.md"])
        let monitor = LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false)
        let published = try await monitor.startMonitoring(library).get().snapshot
        let events = await monitor.events(for: library.id, replayLatest: false)
        let refreshed = try await monitor.rescan(libraryID: library.id).get()
        let discovery = try XCTUnwrap(refreshed.reconciliation)
        XCTAssertNil(discovery.verifiedReplacementIDs(from: published, to: refreshed.snapshot))
        XCTAssertFalse(discovery.isReplacement)
        XCTAssertFalse(refreshed.snapshot.scanGeneration === published.scanGeneration)
        try writeUTF8("changed", to: "A.md", in: library.rootURL)
        let edited = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md"]).get()
        let changes = try XCTUnwrap(edited.reconciliation)
        XCTAssertEqual(changes.verifiedReplacementIDs(from: published, to: edited.snapshot), ids(["A.md"], in: library))
        XCTAssertEqual(changes.verifiedReplacementIDs(from: refreshed.snapshot, to: edited.snapshot), ids(["A.md"], in: library))
        await monitor.shutdown()
        var iterator = events.makeAsyncIterator()
        let firstPublication = await iterator.next()
        XCTAssertEqual(firstPublication, .updated(snapshot: edited.snapshot, reconciliation: changes))
    }

    func testMissingWatcherOrDroppedHistoryDisablesReplacementAndRefreshesUnreportedEdits() async throws {
        let library = try fixture(["A.md", "B.md", "Other.md"])
        let unwatched = LibraryChangeMonitor(eventSource: nil)
        let first = try await unwatched.startMonitoring(library).get().snapshot
        try Self.rewriteRestoringTime(library.rootURL.appending(path: "Other.md"), text: "modified", atomic: false)
        let refreshed = try await unwatched.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md", "B.md"]).get()
        XCTAssertNil(refreshed.reconciliation?.verifiedReplacementIDs(from: first, to: refreshed.snapshot))
        XCTAssertEqual(refreshed.reconciliation?.modified.map(\.relativePath), ["Other.md"])
        await unwatched.shutdown()

        let hashed = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in hashed.withLock { $0.append(path) } })
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .seconds(60)), scanner: scanner, deliverLiveEvents: false)
        let previous = try await monitor.startMonitoring(library).get().snapshot
        hashed.withLock { $0.removeAll() }
        await monitor.ingestForTesting(libraryID: library.id) { _, _ in .fullRescan(rootChanged: false) }
        let recovered = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md", "B.md"]).get()
        XCTAssertNil(recovered.reconciliation?.verifiedReplacementIDs(from: previous, to: recovered.snapshot))
        XCTAssertEqual(hashed.withLock { $0.sorted() }, ["A.md", "B.md", "Other.md"])
        await monitor.shutdown()
    }

    func testStructuralChangesAndAmbiguousOldIdentitiesRediscoverTheEntireBatch() async throws {
        let library = try fixture(["A.md", "B.md", "Folder/C.md", "Keep.md"])
        let root = library.rootURL
        let b = root.appending(path: "B.md")
        let c = root.appending(path: "Folder/C.md")
        let scanner = LibrarySnapshotScanner()
        var previous = try await scanner.scanSnapshot(for: library).get()
        func verifyFallback(_ library: LibraryRecord, paths: Set<String>) async throws {
            let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: paths)).get()
            let changes = LibraryReconciler.reconcile(previous: previous, current: current)
            XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: current))
            try await assertMatchesDiscovery(current, from: previous, in: library)
            previous = current
        }

        try writeUTF8("edit", to: "A.md", in: root)
        try writeUTF8("added", to: "New.md", in: root)
        try await verifyFallback(library, paths: ["A.md", "New.md"])
        try FileManager.default.removeItem(at: b)
        try await verifyFallback(library, paths: ["A.md", "B.md"])
        try FileManager.default.linkItem(at: c, to: b)
        try await verifyFallback(library, paths: ["A.md", "Folder/C.md"])
        // One link remains. The old snapshot still associated this inode with two paths.
        try FileManager.default.removeItem(at: b)
        try await verifyFallback(library, paths: ["A.md", "Folder/C.md"])
        try FileManager.default.removeItem(at: c)
        try FileManager.default.createSymbolicLink(at: c, withDestinationURL: root.appending(path: "Keep.md"))
        try await verifyFallback(library, paths: ["A.md", "Folder/C.md"])
        var excluded = library
        excluded.exclusions.append("Keep.md")
        try await verifyFallback(excluded, paths: ["A.md", "New.md"])
        XCTAssertNil(previous.documents[DocumentID(libraryID: library.id, relativePath: "Keep.md")])
    }

    func testBatchRechecksEarlierFilesAfterLaterHashesEvenWhenTimeAndSizeAreRestored() async throws {
        for atomic in [false, true] {
            let library = try fixture(["A.md", "B.md", "Keep.md"])
            let previous = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            let seen = Mutex<[String]>([])
            let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
                let first = seen.withLock { hashes -> String? in
                    hashes.append(path)
                    return hashes.count == 2 ? hashes.first : nil
                }
                if let first {
                    try Self.rewriteRestoringTime(library.rootURL.appending(path: first), text: "edit", atomic: atomic)
                    try writeUTF8("new", to: "New.md", in: library.rootURL)
                }
            })
            let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: ["A.md", "B.md"])).get()
            let changes = LibraryReconciler.reconcile(previous: previous, current: current)
            XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: current))
            XCTAssertEqual(changes.added.map(\.relativePath), ["New.md"])
            XCTAssertEqual(changes.modified.first?.relativePath, seen.withLock { $0.first })
            try await assertMatchesDiscovery(current, from: previous, in: library)
        }
    }

    func testEditDuringFinalProviderCheckCannotPublishAnOlderHash() async throws {
        let library = try fixture(["A.md", "B.md", "Keep.md"])
        let scanner = LibrarySnapshotScanner()
        let previous = try await scanner.scanSnapshot(for: library).get()
        let inspections = Mutex(0)
        let drive = ICloudDrive { url in
            if url.hasDirectoryPath, inspections.withLock({ $0 += 1; return $0 }) == 2 {
                do {
                    try Self.rewriteRestoringTime(library.rootURL.appending(path: "A.md"), text: "late", atomic: false)
                } catch {
                    XCTFail("Could not inject the racing edit: \(error)")
                }
            }
            return ICloudMetadata(isUbiquitous: false, availability: .local)
        }
        let current = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: ["A.md", "B.md"])).get()
        }
        let changes = LibraryReconciler.reconcile(previous: previous, current: current)
        XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: current))
        XCTAssertEqual(changes.modified.map(\.relativePath), ["A.md"])
        try await assertMatchesDiscovery(current, from: previous, in: library)
    }

    func testAncestorReplacedDuringFinalProviderCheckRequiresDiscoveryEvenWhenLeavesStayPut() async throws {
        let paths: Set<String> = ["Projects/Plans/A.md", "Projects/Plans/B.md"]
        let library = try fixture(Array(paths) + ["Keep.md"])
        let scanner = LibrarySnapshotScanner()
        let previous = try await scanner.scanSnapshot(for: library).get()
        let inspections = Mutex(0)
        let drive = ICloudDrive { url in
            if url.hasDirectoryPath, url.lastPathComponent == library.rootURL.lastPathComponent,
               inspections.withLock({ $0 += 1; return $0 }) == 2 {
                do {
                    let parent = library.rootURL.appending(path: "Projects")
                    let moved = library.rootURL.appending(path: ".Old")
                    try FileManager.default.moveItem(at: parent, to: moved)
                    try writeUTF8("New", to: "Projects/New.md", in: library.rootURL)
                    try FileManager.default.moveItem(at: moved.appending(path: "Plans"), to: parent.appending(path: "Plans"))
                } catch {
                    XCTFail("Could not replace the ancestor during validation: \(error)")
                }
            }
            return ICloudMetadata(isUbiquitous: false, availability: .local)
        }
        let current = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: paths)).get()
        }
        let changes = LibraryReconciler.reconcile(previous: previous, current: current)
        XCTAssertFalse(changes.isReplacement)
        XCTAssertEqual(changes.added.map(\.relativePath), ["Projects/New.md"])
        try await assertMatchesDiscovery(current, from: previous, in: library)
    }

    func testUnavailableWriteGenerationCannotValidateABatchOrReuseSiblingHashes() async throws {
        let library = try fixture(["A.md", "B.md", "Other.md"])
        let previous = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        try Self.rewriteRestoringTime(library.rootURL.appending(path: "Other.md"), text: "modified", atomic: false)
        for generation: UInt32? in [nil, 0] {
            let hashes = Mutex<Set<String>>([])
            let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
                hashes.withLock { _ = $0.insert(path) }
            }, readWriteGeneration: { _ in generation })
            let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: ["A.md", "B.md"])).get()
            let changes = LibraryReconciler.reconcile(previous: previous, current: current)
            XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: current))
            XCTAssertEqual(hashes.withLock { $0 }, ["A.md", "B.md", "Other.md"])
            XCTAssertEqual(changes.modified.map(\.relativePath), ["Other.md"])
        }
    }

    func testHiddenAncestorDuringHashRejectsAllCandidates() async throws {
        let library = try fixture(["Docs/Plans/A.md", "Docs/Plans/B.md", "Keep.md"])
        let previous = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let hidden = library.rootURL.appending(path: "Docs")
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
            if path == "Docs/Plans/A.md" { XCTAssertEqual(chflags(hidden.path, UInt32(UF_HIDDEN)), 0) }
        })
        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: ["Docs/Plans/A.md", "Docs/Plans/B.md"])).get()
        let changes = LibraryReconciler.reconcile(previous: previous, current: current)
        XCTAssertNil(changes.verifiedReplacementIDs(from: previous, to: current))
        XCTAssertEqual(Set(changes.removed), ids(["Docs/Plans/A.md", "Docs/Plans/B.md"], in: library))
        try await assertMatchesDiscovery(current, from: previous, in: library)
    }

    func testLateCloudEvictionKeepsHistoryAndRecoveryDoesNotReplayIt() async throws {
        let library = try fixture(["Local.md", "Other.md", "Cloud.md"])
        let remote = DocumentID(libraryID: library.id, relativePath: "Cloud.md")
        let evicted = Mutex(false)
        let drive = ICloudDrive(metadata: { url in
            let pending = url.lastPathComponent == "Cloud.md" && evicted.withLock { $0 }
            return ICloudMetadata(isUbiquitous: pending, availability: pending ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Scanning must not request downloads") })
        let armed = Mutex(false)
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
            if path == "Cloud.md", armed.withLock({ $0 }) { evicted.withLock { $0 = true } }
        })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let initial = try await monitor.startMonitoring(library).get().snapshot
        armed.withLock { $0 = true }
        let offloaded = try await ICloudDrive.$current.withValue(drive) {
            try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["Local.md", "Cloud.md"]).get()
        }
        XCTAssertNil(offloaded.reconciliation?.verifiedReplacementIDs(from: initial, to: offloaded.snapshot))
        XCTAssertEqual(offloaded.reconciliation?.availabilityChanged, [remote])
        XCTAssertEqual(offloaded.snapshot.pendingPaths["Cloud.md"]?.lastRevision, initial.documents[remote]?.revision)

        try writeUTF8("returned", to: "Cloud.md", in: library.rootURL)
        let returned = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["Local.md", "Other.md"]).get()
        XCTAssertNil(returned.reconciliation?.verifiedReplacementIDs(from: offloaded.snapshot, to: returned.snapshot))
        XCTAssertEqual(returned.reconciliation?.availabilityChanged, [remote])
        XCTAssertEqual(returned.reconciliation?.modified, [remote])
        XCTAssertTrue(returned.snapshot.pendingPaths.isEmpty)
        XCTAssertTrue(returned.snapshot.cloudDocuments.isEmpty)

        try writeUTF8("edited", to: "Local.md", in: library.rootURL)
        let local = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["Local.md", "Other.md"]).get()
        XCTAssertEqual(local.reconciliation?.verifiedReplacementIDs(from: returned.snapshot, to: local.snapshot),
                       ids(["Local.md", "Other.md"], in: library))
        XCTAssertTrue(local.snapshot.pendingPaths.isEmpty)
        XCTAssertTrue(local.snapshot.listedFolderMoves(from: returned.snapshot.baseline).isEmpty)
        XCTAssertEqual(local.reconciliation?.modified.map(\.relativePath), ["Local.md"])
        await monitor.shutdown()
    }

    func testInvalidationsArrivingDuringABatchRemainQueuedForTheNextScan() async throws {
        let library = try fixture(["A.md", "B.md", "Later.md"])
        let started = expectation(description: "Hashing the first batch")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let pause = Mutex(false)
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
            if path == "A.md", pause.withLock({ value in defer { value = false }; return value }) {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        })
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .seconds(60)), scanner: scanner, deliverLiveEvents: false)
        let initial = try await monitor.startMonitoring(library).get().snapshot
        try writeUTF8("first", to: "A.md", in: library.rootURL)
        pause.withLock { $0 = true }
        let scanning = Task {
            await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md", "B.md"])
        }
        await fulfillment(of: [started], timeout: 5)
        try Self.rewriteRestoringTime(library.rootURL.appending(path: "Later.md"), text: "updated!", atomic: false)
        await monitor.ingestForTesting(libraryID: library.id) { _, _ in .rescanPaths(["Later.md"]) }
        release.signal()
        let first = try await scanning.value.get()
        XCTAssertEqual(first.reconciliation?.verifiedReplacementIDs(from: initial, to: first.snapshot), ids(["A.md", "B.md"], in: library))
        // If the process exits before the queued scan, the untouched digest must
        // still carry its original generation so relaunch detects the external edit.
        let relaunched = try await LibrarySnapshotScanner().scanAndReconcile(library, against: first.snapshot.baseline).get()
        XCTAssertEqual(relaunched.reconciliation?.modified.map(\.relativePath), ["Later.md"])
        let next = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md"]).get()
        XCTAssertEqual(next.reconciliation?.verifiedReplacementIDs(from: first.snapshot, to: next.snapshot), ids(["A.md", "Later.md"], in: library))
        XCTAssertEqual(next.reconciliation?.modified.map(\.relativePath), ["Later.md"])
        try await assertMatchesDiscovery(next.snapshot, from: first.snapshot, in: library)
        await monitor.shutdown()
    }

    func testCancelledBatchRetainsAllPathsAndFailedBatchForcesFullRecovery() async throws {
        let library = try fixture(["A.md", "B.md", "C.md", "Keep.md"])
        enum Failure { case cancel, fail }
        let failure = Mutex<Failure?>(nil)
        let hashes = Mutex<[String]>([])
        // Only one three-file batch fits. A leaked reservation on either error
        // path would force the next eligible batch through discovery.
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
            hashes.withLock { $0.append(path) }
            if path == "B.md" {
                switch failure.withLock({ $0 }) {
                case .cancel: withUnsafeCurrentTask { $0?.cancel() }
                case .fail: throw POSIXError(.EIO)
                case nil: break
                }
            }
        }, descriptorBudget: .init { 6 })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let initial = try await monitor.startMonitoring(library).get().snapshot
        for path in ["A.md", "B.md"] { try writeUTF8("edit", to: path, in: library.rootURL) }
        failure.withLock { $0 = .cancel }
        let cancelled = await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md", "B.md"])
        XCTAssertEqual(cancelled, .failure(.cancelled))
        let retained = await monitor.snapshot(for: library.id)
        XCTAssertEqual(retained, initial)

        failure.withLock { $0 = nil }
        let saved = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["C.md"]).get()
        XCTAssertEqual(Set(try XCTUnwrap(saved.reconciliation).modified), ids(["A.md", "B.md"], in: library))
        XCTAssertEqual(saved.reconciliation?.verifiedReplacementIDs(from: initial, to: saved.snapshot), ids(["A.md", "B.md", "C.md"], in: library))

        try writeUTF8("later", to: "B.md", in: library.rootURL)
        failure.withLock { $0 = .fail }
        let failed = await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md", "B.md"])
        guard case .failure(.unreadable) = failed else { return XCTFail("Expected a failed scan") }
        let beforeRecovery = await monitor.snapshot(for: library.id)
        XCTAssertEqual(beforeRecovery, saved.snapshot)
        failure.withLock { $0 = nil }
        hashes.withLock { $0.removeAll() }
        let recovered = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["C.md"]).get()
        XCTAssertEqual(hashes.withLock { $0.sorted() }, ["A.md", "B.md", "C.md", "Keep.md"])
        XCTAssertNil(recovered.reconciliation?.verifiedReplacementIDs(from: saved.snapshot, to: recovered.snapshot))
        try await assertMatchesDiscovery(recovered.snapshot, from: saved.snapshot, in: library)
        let retry = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md", "B.md", "C.md"]).get()
        XCTAssertEqual(retry.snapshot.replacementIDs(from: recovered.snapshot), ids(["A.md", "B.md", "C.md"], in: library))
        await monitor.shutdown()
    }

    private static func rewriteRestoringTime(_ url: URL, text: String, atomic: Bool) throws {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        XCTAssertEqual(Int64(text.utf8.count), info.st_size)
        try Data(text.utf8).write(to: url, options: atomic ? .atomic : [])
        var times = [info.st_atimespec, info.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, &times, 0), 0)
        var after = stat()
        XCTAssertEqual(lstat(url.path, &after), 0)
        XCTAssertEqual(after.st_ino == info.st_ino, !atomic)
        XCTAssertEqual(after.st_mtimespec.tv_sec, info.st_mtimespec.tv_sec)
        XCTAssertEqual(after.st_mtimespec.tv_nsec, info.st_mtimespec.tv_nsec)
    }
}
