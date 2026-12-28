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

    private func denyReads(_ url: URL, directory: Bool = false, body: () throws -> Void) throws {
        XCTAssertEqual(chmod(url.path, directory ? 0o300 : 0), 0)
        defer { XCTAssertEqual(chmod(url.path, directory ? 0o700 : 0o600), 0) }
        try body()
    }

    func testOversizedQueueRecordsCannotSuppressOrReplaceRequests() throws {
        let (queue, library) = try fixture()
        let longPath = String(repeating: "folder/", count: 145) + "Plan.md"
        let metadata = ReviewSubmissionMetadata(title: String(repeating: "\"", count: 160), message: String(repeating: "\"", count: 1000))
        try queue.submit(library: library, path: longPath, revision: revision, requestedAt: Date(), metadata: metadata)
        let request = try XCTUnwrap(queue.pendingRequests().first)
        XCTAssertEqual(request.metadata, metadata)
        let pending = queue.pendingDirectoryURL.appendingPathComponent("\(request.id).json")
        let original = try Data(contentsOf: pending)
        // Valid JSON with whitespace padding distinguishes size rejection from decoding failure.
        let padding = Data(repeating: 32, count: MCPReviewQueue.maxRecordBytes)
        try (original + padding).write(to: pending)
        expectFailure { _ = try queue.pendingRequests() }
        expectFailure { try queue.complete(request, resolution: .applied) }
        XCTAssertEqual(try Data(contentsOf: pending), original + padding)
        try original.write(to: pending)
        try queue.complete(request, resolution: .applied)
        let receipt = queue.acknowledgedDirectoryURL.appendingPathComponent("\(request.id).json")
        try (Data(contentsOf: receipt) + padding).write(to: receipt)
        XCTAssertFalse(queue.hasAcknowledged(libraryID: library.id, path: longPath, revision: revision))
        expectFailure { try queue.submit(library: library, path: longPath, revision: revision) }
        let handle = try FileHandle(forWritingTo: receipt)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(MCPReviewQueue.maxRecordBytes * 16))
        expectFailure { try queue.removeLibrary(library.id) }
        XCTAssertEqual(try handle.seekToEnd(), UInt64(MCPReviewQueue.maxRecordBytes * 16))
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

    func testDrainDistinguishesMissingDeniedAndPartiallyReadableQueue() throws {
        let (queue, library) = try fixture()
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
        try queue.submit(library: library, path: path, revision: revision)
        let request = try XCTUnwrap(queue.pendingRequests().first)
        try denyReads(queue.pendingDirectoryURL, directory: true) {
            expectFailure { _ = try queue.pendingRequests() }
        }
        try denyReads(queue.pendingDirectoryURL.appendingPathComponent("\(request.id).json")) {
            expectFailure { _ = try queue.pendingRequests() }
            try queue.submit(library: library, path: "Other.md", revision: revision)
            XCTAssertEqual(try queue.pendingRequests().map(\.path), ["Other.md"])
        }
        XCTAssertEqual(try queue.pendingRequests().count, 2)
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

    func testUnreadableReceiptBlocksCompletionUntilRetry() throws {
        let (queue, library) = try fixture()
        try queue.submit(library: library, path: path, revision: revision)
        let first = try XCTUnwrap(queue.pendingRequests().first)
        try queue.complete(first, resolution: .applied)
        try queue.submit(library: library, path: path, revision: revision, requestedAt: Date(), metadata: .init(title: "Updated"))
        let request = try XCTUnwrap(queue.pendingRequests().first)
        let url = queue.acknowledgedDirectoryURL.appendingPathComponent("\(request.id).json")
        let bytes = try Data(contentsOf: url)
        try denyReads(url) {
            expectFailure { try queue.complete(request, resolution: .applied) }
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try queue.pendingRequests(), [request])
        try queue.complete(request, resolution: .applied)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
    }

    func testMissingFileRequiresConfirmedPlaceholderToDeferCompletion() throws {
        let (queue, library) = try fixture()
        try queue.submit(library: library, path: path, revision: revision)
        let request = try XCTUnwrap(queue.pendingRequests().first)
        try FileManager.default.removeItem(at: library.rootURL.appendingPathComponent(path))
        try Data().write(to: library.rootURL.appendingPathComponent(".Plan.md.icloud"))
        for confirmed in [false, true] {
            let provider = ICloudDrive(metadata: { url in
                let stub = confirmed && url.lastPathComponent == ".Plan.md.icloud"
                return ICloudMetadata(isUbiquitous: stub, availability: stub ? .cloudOnly : .local)
            })
            let result = ICloudDrive.$current.withValue(provider) { MCPReviewQueue.validateOnDisk(request, in: library) }
            XCTAssertEqual(result, confirmed ? .libraryUnavailable : .stale(currentDiskRevision: nil))
        }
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

    func testCombiningMarkAfterSeparatorDoesNotHideEmptySegment() throws {
        let (queue, library) = try fixture()
        let invalid = "docs//\u{301}name.md"
        let valid = "docs/\u{301}name.md"
        XCTAssertThrowsError(try queue.submit(library: library, path: invalid, revision: revision)) {
            XCTAssertEqual($0 as? MCPReviewQueueError, .invalidRelativePath)
        }
        XCTAssertThrowsError(try MCPArgumentValidator.validateRelativePath(invalid, allowTrailingSlash: false, key: "path"))
        try MCPArgumentValidator.validateRelativePath(valid, allowTrailingSlash: false, key: "path")
        XCTAssertTrue(try queue.submit(library: library, path: valid, revision: revision))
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
