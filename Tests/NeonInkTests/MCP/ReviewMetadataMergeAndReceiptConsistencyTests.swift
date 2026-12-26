import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewMetadataMergeAndReceiptConsistencyTests: XCTestCase {
    private let uuid1 = "550e8400-e29b-41d4-a716-446655440000"
    private let uuid2 = "0194b1c2-3d4e-7f5a-8b9c-0d1e2f3a4b5c"
    private enum AssertionError: Error {
        case unexpectedOutcome
    }

    // MARK: - Shared Fixture & Helpers

    private struct ReviewFixture: Sendable {
        struct Doc: Sendable {
            let path: String
            let revision: String
            let id: DocumentID
        }

        let workspace: URL
        let library: LibraryRecord
        var queue: MCPReviewQueue
        let store: ReviewInboxStore
        let docs: [Doc]
        private let baseDate: Date
        private var step: TimeInterval = 0

        static func make(paths: [String], baseEpoch: TimeInterval) async throws -> ReviewFixture {
            let workspace = FileManager.default.temporaryDirectory
                .appendingPathComponent("NeonInkReviewMergeTests-\(UUID().uuidString)", isDirectory: true)
            let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

            let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
            let queue = MCPReviewQueue(stateURL: workspace.appendingPathComponent("AppSupport/state.json"))
            let store = try ReviewInboxStore(
                storageDirectoryURL: workspace.appendingPathComponent("Review", isDirectory: true)
            )
            let baseDate = Date(timeIntervalSince1970: baseEpoch)

            var docs: [Doc] = []
            var snapshots: [ReviewSnapshotDocument] = []
            for (index, path) in paths.enumerated() {
                let data = Data("# Document \(index + 1)\n".utf8)
                let fileURL = libRoot.appendingPathComponent(path, isDirectory: false)
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: fileURL, options: .atomic)
                let rev = DocumentRevisionHasher.sha256Hex(data: data)
                let docID = DocumentID(libraryID: library.id, relativePath: path)
                docs.append(Doc(path: path, revision: rev, id: docID))
                snapshots.append(ReviewSnapshotDocument(id: docID, title: "item-\(index + 1)", contentRevision: rev))
            }

            _ = try await store.reconcile(
                ReviewLibrarySnapshot(libraryID: library.id, documents: snapshots, capturedAt: baseDate)
            )
            return ReviewFixture(workspace: workspace, library: library, queue: queue, store: store, docs: docs, baseDate: baseDate)
        }

        mutating func nextDate() -> Date {
            step += 1
            return baseDate.addingTimeInterval(step)
        }

        mutating func submit(_ doc: Doc, _ metadata: ReviewSubmissionMetadata?, automatic: Bool) throws -> Bool {
            try queue.submit(
                library: library,
                path: doc.path,
                revision: doc.revision,
                requestedAt: nextDate(),
                metadata: metadata,
                isAutomatic: automatic
            )
        }

        @discardableResult
        mutating func drainSingle(file: StaticString = #filePath, line: UInt = #line) async throws -> ReviewRequestApplicationOutcome {
            let pending = try queue.pendingRequests(forLibraryID: library.id)
            XCTAssertEqual(pending.count, 1, file: file, line: line)
            let req = try XCTUnwrap(pending.first, file: file, line: line)
            XCTAssertEqual(MCPReviewQueue.validateOnDisk(req, in: library), .matchesCurrentDisk, file: file, line: line)
            let outcome = try await store.applyReviewRequest(
                documentID: req.documentID,
                expectedRevision: req.revision,
                at: req.requestedAt,
                metadata: req.metadata,
                isAutomatic: req.isAutomatic
            )
            switch outcome {
            case .requested, .alreadyRequested:
                try queue.complete(req, resolution: .applied, appliedMetadata: outcome.documentState?.submissionMetadata, completedAt: nextDate())
            case .alreadyReviewed:
                try queue.complete(req, resolution: .alreadyReviewed, completedAt: nextDate())
            case .rejected:
                XCTFail("Unexpected store rejection: \(outcome)", file: file, line: line)
            }
            return outcome
        }

        @discardableResult
        mutating func apply(
            _ doc: Doc,
            _ metadata: ReviewSubmissionMetadata?,
            automatic: Bool = false,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> ReviewDocumentState {
            XCTAssertTrue(try submit(doc, metadata, automatic: automatic), file: file, line: line)
            let outcome = try await drainSingle(file: file, line: line)
            guard case .requested(let state) = outcome else {
                XCTFail("Expected .requested, got \(outcome)", file: file, line: line)
                throw AssertionError.unexpectedOutcome
            }
            return state
        }

        func receiptData(for doc: Doc) throws -> Data {
            let id = MCPReviewRequest.makeRequestID(libraryID: library.id, path: doc.path, revision: doc.revision)
            return try Data(contentsOf: queue.acknowledgedDirectoryURL.appendingPathComponent("\(id).json"))
        }

        func replaceWithLegacyReceipt(for doc: Doc) throws {
            let id = MCPReviewRequest.makeRequestID(libraryID: library.id, path: doc.path, revision: doc.revision)
            let url = queue.acknowledgedDirectoryURL.appendingPathComponent("\(id).json")
            var receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: receiptData(for: doc)) as? [String: Any])
            receipt["metadata_hashes"] = ["session_provider": "old", "session_id": "old", "session": "legacy"]
            try JSONSerialization.data(withJSONObject: receipt).write(to: url)
        }

        func assertReceiptOmits(_ forbidden: [String], for doc: Doc, file: StaticString = #filePath, line: UInt = #line) throws {
            let lower = try XCTUnwrap(String(data: receiptData(for: doc), encoding: .utf8), file: file, line: line).lowercased()
            for literal in forbidden {
                XCTAssertFalse(lower.contains(literal.lowercased()), "Receipt leaked '\(literal)'", file: file, line: line)
            }
        }

        mutating func assertRedundant(
            _ payloads: [ReviewSubmissionMetadata],
            for doc: Doc,
            automatic: Bool = false,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws {
            let before = try receiptData(for: doc)
            for payload in payloads {
                XCTAssertFalse(try submit(doc, payload, automatic: automatic), "Expected false for \(payload)", file: file, line: line)
            }
            XCTAssertEqual(try receiptData(for: doc), before, file: file, line: line)
        }
    }

    func testCompleteReplacementOmissionAndLateAutomaticAfterRestart() async throws {
        var fixture = try await ReviewFixture.make(paths: ["plan.md"], baseEpoch: 100)
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let doc = fixture.docs[0]
        let initial = ReviewSubmissionMetadata(title: "Plan", session: ReviewSessionReference(provider: "codex", id: uuid1))
        let replacement = ReviewSubmissionMetadata(session: ReviewSessionReference(provider: "claude-code", id: uuid1))
        _ = try await fixture.apply(doc, initial, automatic: true)
        let explicit = try await fixture.apply(doc, replacement)
        XCTAssertEqual(explicit.submissionMetadata?.session?.claudeResumeCommand, "claude --resume \(uuid1)")
        fixture.queue = MCPReviewQueue(stateURL: fixture.workspace.appendingPathComponent("AppSupport/state.json"))
        try fixture.assertRedundant([replacement], for: doc)
        try fixture.assertRedundant([initial], for: doc, automatic: true)
        let late = ReviewSubmissionMetadata(title: "Ignored", agent: "Runner", session: initial.session)
        let enriched = try await fixture.apply(doc, late, automatic: true)
        XCTAssertEqual(enriched.submissionMetadata, ReviewSubmissionMetadata(title: "Plan", agent: "Runner", session: replacement.session))
        let message = ReviewSubmissionMetadata(message: "Read this")
        let state = try await fixture.apply(doc, message)
        XCTAssertEqual(state.submissionMetadata?.session, replacement.session)
        let next = ReviewSubmissionMetadata(session: ReviewSessionReference(provider: "claude-code", id: uuid2))
        let final = try await fixture.apply(doc, next)
        XCTAssertEqual(final.submissionMetadata?.session, next.session)
        try fixture.assertRedundant([next, message], for: doc)
        try fixture.assertReceiptOmits(["claude-code", "codex", uuid1, uuid2, "Runner", "Read this"], for: doc)
    }

    func testExplicitPromotionOverridesPendingAutomaticEvenWhenPairMatchesReceipt() async throws {
        var fixture = try await ReviewFixture.make(paths: ["plan.md"], baseEpoch: 150)
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let doc = fixture.docs[0]
        let original = ReviewSubmissionMetadata(session: ReviewSessionReference(provider: "codex", id: uuid1))
        let other = ReviewSubmissionMetadata(agent: "Runner", session: ReviewSessionReference(provider: "claude", id: uuid2))
        _ = try await fixture.apply(doc, original, automatic: true)
        XCTAssertTrue(try fixture.submit(doc, other, automatic: true))
        let promoted = try await fixture.apply(doc, original)
        XCTAssertEqual(promoted.submissionMetadata?.session, original.session)
        XCTAssertEqual(promoted.submissionMetadata?.agent, "Runner")
        try fixture.assertRedundant([other], for: doc, automatic: true)
    }

    func testLegacyPartialSessionDoesNotDiscardPendingRequest() async throws {
        var fixture = try await ReviewFixture.make(paths: ["plan.md"], baseEpoch: 175)
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let doc = fixture.docs[0]
        XCTAssertTrue(try fixture.submit(doc, ReviewSubmissionMetadata(title: "Plan"), automatic: false))
        let pending = try XCTUnwrap(fixture.queue.pendingRequests().first)
        let url = fixture.queue.pendingDirectoryURL.appendingPathComponent("\(pending.id).json")
        var request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        request["metadata"] = ["title": "Plan", "session": ["provider": "codex"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: request).write(to: url)
        fixture.queue = MCPReviewQueue(stateURL: fixture.workspace.appendingPathComponent("AppSupport/state.json"))
        XCTAssertEqual(try fixture.queue.pendingRequests(), [pending])
        guard case .requested(let state) = try await fixture.drainSingle() else { return XCTFail("Lost pending review") }
        XCTAssertEqual(state.submissionMetadata, pending.metadata)
    }

    func testLegacyReceiptFingerprintsTheExplicitSessionRetainedByTheInbox() async throws {
        var fixture = try await ReviewFixture.make(paths: ["plan.md"], baseEpoch: 190)
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let doc = fixture.docs[0]
        let original = ReviewSubmissionMetadata(session: ReviewSessionReference(provider: "codex", id: uuid1))
        let replacement = ReviewSubmissionMetadata(session: ReviewSessionReference(provider: "claude", id: uuid2))
        _ = try await fixture.apply(doc, original)
        try fixture.replaceWithLegacyReceipt(for: doc)
        XCTAssertTrue(try fixture.submit(doc, replacement, automatic: true))
        let late = try await fixture.drainSingle()
        XCTAssertEqual(late.documentState?.submissionMetadata, original)
        try fixture.assertRedundant([original], for: doc)
        let updated = try await fixture.apply(doc, replacement)
        XCTAssertEqual(updated.submissionMetadata, replacement)
    }

    func testLegacyReceiptRetryCannotReopenReviewedRevision() async throws {
        var fixture = try await ReviewFixture.make(paths: ["plan.md"], baseEpoch: 200)
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let doc = fixture.docs[0]
        let metadata = ReviewSubmissionMetadata(session: ReviewSessionReference(provider: "codex", id: uuid1))
        let state = try await fixture.apply(doc, metadata)
        _ = try await fixture.store.markReviewed(documentID: doc.id, expected: state.inboxTarget, at: fixture.nextDate())
        try fixture.replaceWithLegacyReceipt(for: doc)
        XCTAssertTrue(try fixture.submit(doc, metadata, automatic: false))
        guard case .alreadyReviewed = try await fixture.drainSingle() else { return XCTFail("Review reopened") }
        try fixture.assertRedundant([metadata], for: doc)
    }
}
