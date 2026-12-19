import Foundation
@testable import NeonInkCore
import os
import XCTest

final class MCPReviewQueueMonitorTests: XCTestCase {
    private struct FileDescriptorAudit: Sendable {
        var opened: [Int32] = []
        var closed: [(fd: Int32, result: Int32)] = []
    }

    private func makeTempDirectory(prefix: String = "NeonInkMCPMonitorTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha256(_ text: String) -> String {
        DocumentRevisionHasher.sha256Hex(data: Data(text.utf8))
    }

    func testRepeatedStopsCloseDirectoryDescriptorExactlyOnceWithoutDoubleClose() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMonitorRepeatedStop")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")

        for iteration in 0..<40 {
            let audit = OSAllocatedUnfairLock(initialState: FileDescriptorAudit())
            let queue = MCPReviewQueue(stateURL: stateURL)

            do {
                let monitor = MCPReviewQueueMonitor(
                    queue: queue,
                    coalesceInterval: 0.01,
                    onOpenFileDescriptorForTesting: { fd in
                        audit.withLock { $0.opened.append(fd) }
                    },
                    onCloseFileDescriptorForTesting: { fd, result in
                        audit.withLock { $0.closed.append((fd, result)) }
                    }
                )

                let stream = monitor.start()
                let consumer = Task {
                    for await _ in stream {}
                }

                // Trigger repeated stops back-to-back before the async DispatchSource cancel handler
                // runs, including concurrent consumer termination and subsequent deinit.
                consumer.cancel()
                monitor.stop()
                monitor.stop()
                monitor.stop()

                await consumer.value
                monitor.drainDispatchQueueForTesting()
            }

            let snapshot = audit.withLock { $0 }
            XCTAssertEqual(snapshot.opened.count, 1, "Iteration \(iteration): expected 1 opened fd")
            XCTAssertEqual(snapshot.closed.count, 1, "Iteration \(iteration): expected exactly 1 close")
            XCTAssertEqual(snapshot.closed.first?.fd, snapshot.opened.first, "Iteration \(iteration): fd mismatch")
            XCTAssertEqual(snapshot.closed.first?.result, 0, "Iteration \(iteration): close must succeed without EBADF")
        }
    }

    func testConcurrentStopsAndStreamTerminationCloseDescriptorOnce() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMonitorConcurrentStop")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let audit = OSAllocatedUnfairLock(initialState: FileDescriptorAudit())
        let queue = MCPReviewQueue(stateURL: stateURL)

        let monitor = MCPReviewQueueMonitor(
            queue: queue,
            coalesceInterval: 0.01,
            onOpenFileDescriptorForTesting: { fd in
                audit.withLock { $0.opened.append(fd) }
            },
            onCloseFileDescriptorForTesting: { fd, result in
                audit.withLock { $0.closed.append((fd, result)) }
            }
        )

        let stream = monitor.start()
        let consumer = Task {
            for await _ in stream {}
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                consumer.cancel()
            }
            for _ in 0..<16 {
                group.addTask {
                    monitor.stop()
                }
            }
        }

        await consumer.value
        monitor.drainDispatchQueueForTesting()

        let snapshot = audit.withLock { $0 }
        XCTAssertEqual(snapshot.opened.count, 1)
        XCTAssertEqual(snapshot.closed.count, 1)
        XCTAssertEqual(snapshot.closed.first?.fd, snapshot.opened.first)
        XCTAssertEqual(snapshot.closed.first?.result, 0)
    }

    func testStopBeforeStartIsIdempotentAndDoesNotOpenDescriptorOrCreateDirectories() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMonitorStopBeforeStart")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let audit = OSAllocatedUnfairLock(initialState: FileDescriptorAudit())
        let queue = MCPReviewQueue(stateURL: stateURL)

        let monitor = MCPReviewQueueMonitor(
            queue: queue,
            coalesceInterval: 0.01,
            onOpenFileDescriptorForTesting: { fd in
                audit.withLock { $0.opened.append(fd) }
            },
            onCloseFileDescriptorForTesting: { fd, result in
                audit.withLock { $0.closed.append((fd, result)) }
            }
        )

        monitor.stop()
        monitor.stop()

        let stream = monitor.start()
        var received = 0
        for await _ in stream {
            received += 1
        }

        monitor.drainDispatchQueueForTesting()

        XCTAssertEqual(received, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.queueDirectoryURL.path))
        let snapshot = audit.withLock { $0 }
        XCTAssertTrue(snapshot.opened.isEmpty)
        XCTAssertTrue(snapshot.closed.isEmpty)
    }

    func testStopRacingDuringWatcherAttachCleansUpWithoutSuspendedSourceCrashOrLeak() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMonitorAttachStopRace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let audit = OSAllocatedUnfairLock(initialState: FileDescriptorAudit())
        let monitorBox = OSAllocatedUnfairLock<MCPReviewQueueMonitor?>(initialState: nil)
        let queue = MCPReviewQueue(stateURL: stateURL)

        let monitor = MCPReviewQueueMonitor(
            queue: queue,
            coalesceInterval: 0.01,
            beforeInstallDirectoryWatcherForTesting: {
                let target = monitorBox.withLock { $0 }
                target?.stop()
            },
            onOpenFileDescriptorForTesting: { fd in
                audit.withLock { $0.opened.append(fd) }
            },
            onCloseFileDescriptorForTesting: { fd, result in
                audit.withLock { $0.closed.append((fd, result)) }
            }
        )
        monitorBox.withLock { $0 = monitor }
        defer { monitorBox.withLock { $0 = nil } }

        let stream = monitor.start()
        var received = 0
        for await _ in stream {
            received += 1
        }

        // Calling stop() again after the racing stop must remain a no-op.
        monitor.stop()
        monitor.drainDispatchQueueForTesting()

        XCTAssertEqual(received, 0)
        let snapshot = audit.withLock { $0 }
        XCTAssertEqual(snapshot.opened.count, 1)
        XCTAssertEqual(snapshot.closed.count, 1)
        XCTAssertEqual(snapshot.closed.first?.fd, snapshot.opened.first)
        XCTAssertEqual(snapshot.closed.first?.result, 0)
    }

    func testRepeatedStartIsIdempotentAttachesSingleWatcherAndDeliversWakesToActiveStreams() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMonitorRepeatedStart")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)

        let audit = OSAllocatedUnfairLock(initialState: FileDescriptorAudit())
        let consumerQueue = MCPReviewQueue(stateURL: stateURL)
        let monitor = MCPReviewQueueMonitor(
            queue: consumerQueue,
            coalesceInterval: 0.01,
            onOpenFileDescriptorForTesting: { fd in
                audit.withLock { $0.opened.append(fd) }
            },
            onCloseFileDescriptorForTesting: { fd, result in
                audit.withLock { $0.closed.append((fd, result)) }
            }
        )
        defer { monitor.stop() }

        let wake1 = expectation(description: "First stream receives initial wake")
        let wake2First = expectation(description: "Second stream receives initial wake")
        let wake2Second = expectation(description: "Second stream stays active after first stream terminates")
        let readyForSecondWake = OSAllocatedUnfairLock(initialState: false)

        let startFirstConsumer: (AsyncStream<Void>) -> Task<Void, Never> = { stream in
            Task {
                for await _ in stream {
                    wake1.fulfill()
                    break
                }
            }
        }

        let task1 = startFirstConsumer(monitor.start())
        defer { task1.cancel() }
        let stream2 = monitor.start()

        // Second start() must reuse the single directory watcher without opening another fd
        // or creating/cancelling a suspended DispatchSource.
        XCTAssertEqual(audit.withLock { $0.opened.count }, 1)
        XCTAssertEqual(audit.withLock { $0.closed.count }, 0)

        let task2 = Task {
            var gotFirst = false
            for await _ in stream2 {
                if !gotFirst {
                    gotFirst = true
                    wake2First.fulfill()
                } else if readyForSecondWake.withLock({ $0 }) {
                    wake2Second.fulfill()
                    break
                }
            }
        }
        defer { task2.cancel() }

        let producerQueue = MCPReviewQueue(stateURL: stateURL)
        XCTAssertTrue(try producerQueue.submit(library: library, path: "one.md", revision: sha256("# One\n")))

        await fulfillment(of: [wake1, wake2First], timeout: 3.0)
        await task1.value

        // First stream terminated while second stream is still active: monitor stays running.
        monitor.drainDispatchQueueForTesting()
        XCTAssertEqual(audit.withLock { $0.closed.count }, 0)

        readyForSecondWake.withLock { $0 = true }
        XCTAssertTrue(try producerQueue.submit(library: library, path: "two.md", revision: sha256("# Two\n")))
        await fulfillment(of: [wake2Second], timeout: 3.0)
        await task2.value

        monitor.stop()
        monitor.stop()
        monitor.drainDispatchQueueForTesting()

        let snapshot = audit.withLock { $0 }
        XCTAssertEqual(snapshot.opened.count, 1)
        XCTAssertEqual(snapshot.closed.count, 1)
        XCTAssertEqual(snapshot.closed.first?.fd, snapshot.opened.first)
        XCTAssertEqual(snapshot.closed.first?.result, 0)
    }

    func testCancellingSoleStreamStopsMonitorAndSubsequentStopOrStartIsIdempotent() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMonitorSoleStreamCancel")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let audit = OSAllocatedUnfairLock(initialState: FileDescriptorAudit())
        let closedExpectation = expectation(description: "Directory descriptor closes when sole stream terminates")

        let queue = MCPReviewQueue(stateURL: stateURL)
        let monitor = MCPReviewQueueMonitor(
            queue: queue,
            coalesceInterval: 0.01,
            onOpenFileDescriptorForTesting: { fd in
                audit.withLock { $0.opened.append(fd) }
            },
            onCloseFileDescriptorForTesting: { fd, result in
                audit.withLock { $0.closed.append((fd, result)) }
                closedExpectation.fulfill()
            }
        )

        let stream = monitor.start()
        let consumer = Task {
            for await _ in stream {}
        }
        consumer.cancel()
        await consumer.value

        await fulfillment(of: [closedExpectation], timeout: 3.0)

        // Subsequent stop() calls and start() after stop must be idempotent no-ops.
        monitor.stop()
        monitor.stop()
        let postStopStream = monitor.start()
        var postStopEvents = 0
        for await _ in postStopStream {
            postStopEvents += 1
        }
        monitor.drainDispatchQueueForTesting()

        XCTAssertEqual(postStopEvents, 0)
        let snapshot = audit.withLock { $0 }
        XCTAssertEqual(snapshot.opened.count, 1)
        XCTAssertEqual(snapshot.closed.count, 1)
        XCTAssertEqual(snapshot.closed.first?.fd, snapshot.opened.first)
        XCTAssertEqual(snapshot.closed.first?.result, 0)
    }

    func testDeinitWithoutExplicitStopCancelsActiveSourceAndClosesDescriptorOnce() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMonitorDeinitCleanup")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let audit = OSAllocatedUnfairLock(initialState: FileDescriptorAudit())
        let closedExpectation = expectation(description: "Cancel handler closes descriptor after deinit")

        let heldStream: AsyncStream<Void>
        do {
            let queue = MCPReviewQueue(stateURL: stateURL)
            let monitor = MCPReviewQueueMonitor(
                queue: queue,
                coalesceInterval: 0.01,
                onOpenFileDescriptorForTesting: { fd in
                    audit.withLock { $0.opened.append(fd) }
                },
                onCloseFileDescriptorForTesting: { fd, result in
                    audit.withLock { $0.closed.append((fd, result)) }
                    closedExpectation.fulfill()
                }
            )
            heldStream = monitor.start()
            // Intentionally do not call `monitor.stop()` while `heldStream` outlives `monitor`.
        }

        var received = 0
        for await _ in heldStream {
            received += 1
        }

        await fulfillment(of: [closedExpectation], timeout: 3.0)
        XCTAssertEqual(received, 0)

        let snapshot = audit.withLock { $0 }
        XCTAssertEqual(snapshot.opened.count, 1)
        XCTAssertEqual(snapshot.closed.count, 1)
        XCTAssertEqual(snapshot.closed.first?.fd, snapshot.opened.first)
        XCTAssertEqual(snapshot.closed.first?.result, 0)
    }
}
