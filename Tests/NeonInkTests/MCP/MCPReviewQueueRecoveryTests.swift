import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class MCPReviewQueueRecoveryTests: XCTestCase {
    private let path = "Plan.md"
    private let revision = sha256("# Plan")

    private func fixture() throws -> (MCPReviewQueue, LibraryRecord) {
        let root = try makeTempDirectory().resolvingSymlinksInPath()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let notes = root.appendingPathComponent("Notes")
        try writeUTF8("# Plan", to: path, in: notes)
        return (MCPReviewQueue(stateURL: root.appendingPathComponent("state.json")),
                LibraryRecord(displayName: "Notes", rootPath: notes.path, rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: notes))))
    }

    private func expectFailure(_ body: () throws -> Void, line: UInt = #line) {
        XCTAssertThrowsError(try body(), line: line) { error in
            guard case .storageFailure = error as? MCPReviewQueueError else {
                return XCTFail("Unexpected error \(error)", line: line)
            }
        }
    }

    private func denyReads(_ url: URL, body: () throws -> Void) throws {
        XCTAssertEqual(chmod(url.path, 0), 0)
        defer { XCTAssertEqual(chmod(url.path, 0o600), 0) }
        try body()
    }

    func testUnreadableEnrichmentSurvivesRetryAndLateCompletion() throws {
        let (queue, library) = try fixture()
        func retry() throws -> Bool {
            try queue.submit(library: library, path: path, revision: revision, requestedAt: Date(), isAutomatic: true)
        }
        XCTAssertTrue(try retry())
        let original = try XCTUnwrap(queue.pendingRequests().first)
        try queue.submit(library: library, path: path, revision: revision, requestedAt: Date(), metadata: .init(title: "Keep me"))
        let url = queue.pendingDirectoryURL.appendingPathComponent("\(original.id).json")
        let bytes = try Data(contentsOf: url)
        try denyReads(url) {
            expectFailure { _ = try retry() }
            for resolution in [MCPReviewRequestResolution.applied, .alreadyReviewed, .stale] {
                expectFailure { try queue.complete(original, resolution: resolution) }
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertFalse(queue.hasAcknowledged(libraryID: library.id, path: path, revision: revision))
        XCTAssertFalse(try retry())
        try queue.complete(original, resolution: .applied)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let enriched = try XCTUnwrap(queue.pendingRequests().first)
        XCTAssertEqual(enriched.metadata?.title, "Keep me")
        try queue.complete(enriched, resolution: .applied)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
    }

    func testInvalidPendingCannotBeCompletedOrOverwritten() throws {
        let (queue, library) = try fixture()
        try queue.submit(library: library, path: path, revision: revision)
        let request = try XCTUnwrap(queue.pendingRequests().first)
        let url = queue.pendingDirectoryURL.appendingPathComponent("\(request.id).json")
        let bytes = Data("{".utf8)
        try bytes.write(to: url)
        expectFailure { try queue.complete(request, resolution: .applied) }
        expectFailure { try queue.submit(library: library, path: path, revision: revision) }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertFalse(queue.hasAcknowledged(libraryID: library.id, path: path, revision: revision))
    }

    func testReceiptMustBeReadableAndMatchRequest() throws {
        let (queue, library) = try fixture()
        try queue.submit(library: library, path: path, revision: revision)
        let request = try XCTUnwrap(queue.pendingRequests().first)
        try queue.complete(request, resolution: .applied)
        let url = queue.acknowledgedDirectoryURL.appendingPathComponent("\(request.id).json")
        let bytes = try Data(contentsOf: url)
        func acknowledged() -> Bool {
            MCPReviewQueue(stateURL: queue.stateURL).hasAcknowledged(libraryID: library.id, path: path, revision: revision)
        }
        XCTAssertTrue(acknowledged())
        try denyReads(url) {
            expectFailure { try queue.submit(library: library, path: path, revision: revision) }
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        for (key, value) in ["path": "other.md", "revision": sha256("other"), "request_id": sha256("id"), "library_id": UUID().uuidString, "resolution": "stale"] {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            json[key] = value
            try JSONSerialization.data(withJSONObject: json).write(to: url)
            XCTAssertFalse(acknowledged(), key)
        }
        try Data().write(to: url)
        XCTAssertFalse(acknowledged())
        XCTAssertTrue(try queue.submit(library: library, path: path, revision: revision))
        try queue.complete(try XCTUnwrap(queue.pendingRequests().first), resolution: .applied)
        XCTAssertTrue(acknowledged())
    }

    func testOffloadedRequestRemainsPendingUntilLocalDrain() throws {
        let (queue, library) = try fixture()
        try queue.submit(library: library, path: path, revision: revision)
        let request = try XCTUnwrap(queue.pendingRequests().first)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library), .matchesCurrentDisk)
        for availability in [ICloudAvailability.cloudOnly, .downloading, .local] {
            let provider = ICloudDrive(metadata: { url in
                let note = url.lastPathComponent == "Plan.md"
                return ICloudMetadata(isUbiquitous: note, availability: note ? availability : .local)
            })
            let pending = try XCTUnwrap(queue.pendingRequests().first)
            XCTAssertEqual(pending, request)
            let validation = ICloudDrive.$current.withValue(provider) { MCPReviewQueue.validateOnDisk(pending, in: library) }
            XCTAssertEqual(validation, availability == .local ? .matchesCurrentDisk : .libraryUnavailable)
            switch validation {
            case .libraryUnavailable: continue
            case .matchesCurrentDisk: try queue.complete(pending, resolution: .applied)
            case .stale: try queue.complete(pending, resolution: .stale)
            }
        }
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
        XCTAssertTrue(queue.hasAcknowledged(libraryID: library.id, path: path, revision: revision))
    }

    func testSyncFailureLeavesPendingAndReceiptIntactWithoutWake() async throws {
        let (queue, library) = try fixture()
        try queue.submit(library: library, path: path, revision: revision, requestedAt: Date(), isAutomatic: true)
        let first = try XCTUnwrap(queue.pendingRequests().first)
        try queue.complete(first, resolution: .applied)
        try queue.submit(library: library, path: path, revision: revision)
        let request = try XCTUnwrap(queue.pendingRequests().first)
        let pending = queue.pendingDirectoryURL.appendingPathComponent("\(request.id).json")
        let receipt = queue.acknowledgedDirectoryURL.appendingPathComponent("\(request.id).json")
        let pendingBytes = try Data(contentsOf: pending)
        let receiptBytes = try Data(contentsOf: receipt)
        let stream: AsyncStream<Void>
        do {
            let failing = MCPReviewQueue(stateURL: queue.stateURL, maxAcknowledgedReceipts: 10, syncFile: { _ in EIO })
            stream = failing.wakeStream()
            expectFailure {
                try failing.submitVerified(library: library, path: path, expectedRevision: revision, metadata: .init(title: "New")) { library }
            }
            expectFailure { try failing.complete(request, resolution: .applied) }
        }
        for await _ in stream { XCTFail("Failed submission issued a wake") }
        XCTAssertEqual(try Data(contentsOf: pending), pendingBytes)
        XCTAssertEqual(try Data(contentsOf: receipt), receiptBytes)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: queue.queueDirectoryURL.path).contains { $0.hasPrefix(".tmp-") })
        try queue.complete(request, resolution: .applied)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
    }
}
