import Foundation
@testable import NeonInkCore
import Synchronization
import XCTest

/// Compare both index strategies on the same note shapes, independent of the
/// production planner. Each measurement starts with a real set of replacements.
@MainActor
final class IndexStrategyPerformanceTests: XCTestCase {
    private func path(_ number: Int) -> String {
        let folder = "Groups/Area \(number % 40)/Shelf \((number / 40) % 10)"
        return folder + (number < 400 && number % 11 == 8 ? "/README.md" : "/Note \(number).md")
    }

    private func content(_ number: Int, version: Int = 0) -> Data {
        let tags = number % 100 == 0 ? "rare, " : ""
        let task = number % 6 == 0 ? "- [ ] Check report" : "A completed item"
        let text = """
        ---
        tags: [work/team\(number % 8), \(tags)notes]
        aliases: [Log \(number)]
        ---
        # Project report \(number)
        Revision \(version). #topic/area\(number % 32)
        \(task)
        See [[Note 0]] and [[Future meeting \(number % 21)]].

        """ + String(repeating: "The tram leaves at seven. The field notes cover the route and return trip. ", count: number % 20 == 3 ? 60 : 5 + number % 9)
        return Data(text.utf8)
    }

    func testReplacementCrossover() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let size = environment["NEONINK_INDEX_BENCH_NOTES"] else {
            throw XCTSkip("Set NEONINK_INDEX_BENCH_NOTES to compare targeted and full syncs.")
        }
        let count = try XCTUnwrap(Int(size).flatMap { (120...50_000).contains($0) ? $0 : nil })
        let samples = try XCTUnwrap(Int(environment["NEONINK_INDEX_BENCH_SAMPLES"] ?? "3").flatMap { (1...9).contains($0) ? $0 : nil })
        let values = (environment["NEONINK_INDEX_BENCH_PERCENTAGES"] ?? "1,5,10,25,50,75,100").split(separator: ",")
        let percentages = try values.map { raw in try XCTUnwrap(Int(raw).flatMap { (1...100).contains($0) ? $0 : nil }) }
        guard !percentages.isEmpty, percentages.count == Set(percentages).count else { return XCTFail("Specify distinct percentages from 1 to 100.") }

        enum Input: String { case snapshot, replacement, disk }
        let selected = (environment["NEONINK_INDEX_BENCH_INPUTS"] ?? "snapshot,disk").split(separator: ",")
        let inputs = try selected.map { try XCTUnwrap(Input(rawValue: String($0))) }
        guard !inputs.isEmpty, inputs.count == Set(inputs).count else { return XCTFail("Specify distinct scan inputs.") }

        let directory = try makeTempDirectory(prefix: "IndexStrategy").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Notes")
        for i in 0..<min(count, 400) {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(path(i)).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        for i in 0..<count { try content(i).write(to: folder.appendingPathComponent(path(i))) }
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path, rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: folder)))
        // At 100 percent both strategies report the same row count, so check the choice itself.
        for reuse in [true, false] {
            XCTAssertTrue(SearchLibraryCoverage.prefersBatch(changes: count, documents: count, reuseInventory: reuse, limit: count))
        }
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: directory.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index, incrementalBatchLimit: count)
        var previous = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: previous)
        let rows = Mutex<[Int]>([])
        await index.observeSyncMetadataForTesting { n in rows.withLock { $0.append(n) } }

        var version = 0
        var needsInventory = false
        var timings: [String: [Double]] = [:]
        for sample in 0...samples {
            let reverse = !sample.isMultiple(of: 2)
            for percentage in reverse ? Array(percentages.reversed()) : percentages {
                let edits = count * percentage / 100
                for input in reverse ? Array(inputs.reversed()) : inputs {
                    let withSnapshot = input != .disk
                    if withSnapshot, needsInventory {
                        // A disk-only sync doesn't certify a scanner generation.
                        // Rejoin it outside the timer before comparing the two paths.
                        _ = try await index.syncLibrary(library, snapshot: previous)
                    }
                    for full in [reverse, !reverse] {
                        version += 1
                        for offset in 0..<edits {
                            try content(offset, version: version).write(to: folder.appendingPathComponent(path(offset)), options: .atomic)
                        }
                        let snapshot: LibrarySnapshot
                        if input == .replacement {
                            let paths = Set((0..<edits).map(path))
                            snapshot = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, paths: paths)).get()
                            guard snapshot.hasInheritedInventory else {
                                return XCTFail("The scanner needed full discovery for \(edits) edits. Use a smaller batch on local APFS.")
                            }
                        } else {
                            snapshot = try await scanner.scanSnapshot(for: library).get()
                        }
                        let delta = LibraryReconciler.reconcile(previous: previous, current: snapshot)
                        XCTAssertEqual(delta.modified.count, edits)
                        let changes = withSnapshot ? delta : LibraryReconciliation(libraryID: library.id, modified: delta.modified)
                        rows.withLock { $0.removeAll() }
                        let start = ContinuousClock.now
                        try await coordinator.enqueueSync(for: library, reconciliation: changes, forceFullSync: full, snapshot: withSnapshot ? snapshot : nil)
                        let elapsed = start.duration(to: .now).components
                        let name = "\(input.rawValue).\(percentage).\(full ? "full" : "targeted")"
                        if sample > 0 {
                            timings[name, default: []].append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
                        }
                        XCTAssertEqual(rows.withLock { $0 }, [full ? count : edits], name)
                        let indexed = try await index.indexedRevisions(for: library.id)
                        XCTAssertEqual(indexed.count, count)
                        XCTAssertTrue(snapshot.documents.values.allSatisfy { indexed[$0.id.relativePath] == $0.revision }, name)
                        previous = snapshot
                    }
                    needsInventory = !withSnapshot
                }
            }
        }
        for (name, values) in timings.sorted(by: { $0.key < $1.key }) {
            let ordered = values.sorted()
            XCTAssertEqual(ordered.count, samples)
            let median = (ordered[(samples - 1) / 2] + ordered[samples / 2]) / 2
            print("Index \(count) \(name) medianMs=\(median) samples=\(values)")
        }
    }
}
