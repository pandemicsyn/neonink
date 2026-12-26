import Foundation
@testable import NeonInkCore
import Synchronization
import XCTest

final class LibraryChangeMonitorRestartTests: XCTestCase {
    func testLateCancellationFromStoppedLibraryDoesNotForceFullHashAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        for path in ["A.md", "B.md"] {
            try Data(path.utf8).write(to: root.appendingPathComponent(path))
        }

        let started = expectation(description: "First scan reached discovery")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let first = Mutex(true)
        let hashed = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(afterDiscoveryForTesting: {
            let shouldPause = first.withLock { pending in
                defer { pending = false }
                return pending
            }
            if shouldPause {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        }, beforeHashForTesting: { path in hashed.withLock { $0.append(path) } })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let stopped = Task { await monitor.startMonitoring(library) }
        await fulfillment(of: [started], timeout: 5)
        await monitor.stopMonitoring(libraryID: library.id)
        _ = try await monitor.startMonitoring(library).get()
        release.signal()
        let result = await stopped.value
        XCTAssertEqual(result, .failure(.cancelled))

        hashed.withLock { $0.removeAll() }
        _ = try await monitor.rescan(libraryID: library.id, forceFullHash: false, dirtyRelativePaths: ["A.md"]).get()
        XCTAssertEqual(hashed.withLock { $0 }, ["A.md"])
        await monitor.shutdown()
    }
}
