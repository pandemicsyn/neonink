import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewMetadataMergeAndReceiptConsistencyTests: XCTestCase {
    private let uuid1 = "550e8400-e29b-41d4-a716-446655440000"
    private let uuid2 = "0194b1c2-3d4e-7f5a-8b9c-0d1e2f3a4b5c"
    private var codexURL1: String { "codex://threads/\(uuid1)" }
    private var codexURL2: String { "codex://threads/\(uuid2)" }
    private var claudeCmd1: String { "claude --resume \(uuid1)" }
    private var claudeCmd2: String { "claude --resume \(uuid2)" }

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
        let queue: MCPReviewQueue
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
                try queue.complete(req, resolution: .applied, completedAt: nextDate())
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

    private func ref(_ provider: String? = nil, id: String? = nil, url: String? = nil) -> ReviewSessionReference {
        ReviewSessionReference(provider: provider, id: id, url: url)
    }

    private func meta(
        title: String? = nil,
        message: String? = nil,
        agent: String? = nil,
        session: ReviewSessionReference? = nil
    ) -> ReviewSubmissionMetadata {
        ReviewSubmissionMetadata(title: title, message: message, agent: agent, session: session)
    }

    private func meta(_ session: ReviewSessionReference) -> ReviewSubmissionMetadata {
        ReviewSubmissionMetadata(session: session)
    }

    private func assertSession(
        _ session: ReviewSessionReference?,
        provider: String?,
        id: String?,
        codexURL: String? = nil,
        claudeCommand: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(session?.provider, provider, file: file, line: line)
        XCTAssertEqual(session?.id, id, file: file, line: line)
        XCTAssertEqual(session?.codexURL?.absoluteString, codexURL, file: file, line: line)
        XCTAssertEqual(session?.claudeResumeCommand, claudeCommand, file: file, line: line)
    }

    // MARK: - 1. Shared Canonical Session & Metadata Merge Rules

    func testSharedSessionAndMetadataMergeRulesCoverDefaultsPreserveExistingAndNoCrossAssociation() {
        let codex1 = ref("codex", id: uuid1)
        let claude1 = ref("claude-code", id: uuid1)
        let claudeShort1 = ref("claude", id: uuid1)
        let codex2 = ref("codex", id: uuid2)
        let claude2 = ref("claude-code", id: uuid2)
        let idOnly1 = ref(id: uuid1)
        let idOnly2 = ref(id: uuid2)
        let codexOnly = ref("codex")
        let claudeOnly = ref("claude-code")

        let defaultCases: [(ReviewSessionReference, ReviewSessionReference, ReviewSessionReference, String?, String?)] = [
            (codex1, idOnly1, codex1, codexURL1, nil),
            (claude1, idOnly1, claude1, nil, claudeCmd1),
            (claudeShort1, idOnly1, claudeShort1, nil, claudeCmd1),
            (codexOnly, idOnly1, codex1, codexURL1, nil),
            (claudeOnly, idOnly1, claude1, nil, claudeCmd1),
            (idOnly1, codexOnly, codex1, codexURL1, nil),
            (idOnly1, claudeOnly, claude1, nil, claudeCmd1),
            (codex1, idOnly2, idOnly2, nil, nil),
            (codex1, claude1, claude1, nil, claudeCmd1),
            (claude1, codex1, codex1, codexURL1, nil),
            (codex1, claudeOnly, codex1, codexURL1, nil),
            (codex1, codexOnly, codex1, codexURL1, nil)
        ]
        for (existing, incoming, expected, expectedURL, expectedCmd) in defaultCases {
            let merged = ReviewSessionReference.merge(existing: existing, incoming: incoming)
            XCTAssertEqual(merged, expected)
            assertSession(merged, provider: expected.provider, id: expected.id, codexURL: expectedURL, claudeCommand: expectedCmd)
        }

        let preserveCases: [(ReviewSessionReference, ReviewSessionReference, ReviewSessionReference)] = [
            (codexOnly, claudeOnly, codexOnly),
            (codexOnly, claude2, codexOnly),
            (codexOnly, idOnly1, codex1),
            (codexOnly, codex1, codex1),
            (idOnly1, codex2, idOnly1),
            (idOnly1, idOnly2, idOnly1),
            (idOnly1, codexOnly, codex1),
            (idOnly1, codex1, codex1),
            (codex1, claude1, codex1)
        ]
        for (existing, incoming, expected) in preserveCases {
            XCTAssertEqual(ReviewSessionReference.merge(existing: existing, incoming: incoming, preserveExisting: true), expected)
        }

        let preserved = ReviewSubmissionMetadata.merge(
            existing: meta(title: "Explicit Title", session: codexOnly),
            incoming: meta(title: "Auto Title", message: "Auto Note", agent: "Claude", session: claude2),
            preserveExisting: true
        )
        XCTAssertEqual(preserved?.title, "Explicit Title")
        XCTAssertEqual(preserved?.message, "Auto Note")
        XCTAssertEqual(preserved?.agent, "Claude")
        XCTAssertEqual(preserved?.session, codexOnly)

        let titleAndSameID = ReviewSubmissionMetadata.merge(
            existing: meta(title: "Old", session: codex1),
            incoming: meta(title: "New", session: idOnly1)
        )
        XCTAssertEqual(titleAndSameID?.title, "New")
        XCTAssertEqual(titleAndSameID?.session, codex1)
        XCTAssertEqual(titleAndSameID?.session?.codexURL?.absoluteString, codexURL1)
    }

    // MARK: - 2. Full Session Matrix & Legacy Receipt Hash Parity

    func testReceiptHashMergeAndFilterNovelFieldsMatchCanonicalMergeAcrossFullSessionMatrix() throws {
        typealias Hashes = PersistedMCPReviewMetadataHashes
        let candidates: [ReviewSessionReference?] = [
            nil, ref("codex"), ref("claude-code"), ref(id: uuid1), ref(id: uuid2),
            ref("codex", id: uuid1), ref("claude-code", id: uuid1),
            ref("codex", id: uuid2), ref("claude-code", id: uuid2),
            ref("opencode", id: "ses_opaque_1")
        ]

        for preserve in [false, true] {
            for existingSession in candidates {
                for incomingSession in candidates {
                    let existingMeta = existingSession.map { meta($0) }
                    let incomingMeta = incomingSession.map { meta($0) }
                    let ctx = "existing=\(String(describing: existingSession)) incoming=\(String(describing: incomingSession)) preserve=\(preserve)"

                    let canonical = ReviewSubmissionMetadata.merge(existing: existingMeta, incoming: incomingMeta, preserveExisting: preserve)
                    let existingHashes = Hashes.from(existingMeta)
                    let mergedHashes = Hashes.merge(existing: existingHashes, incoming: Hashes.from(incomingMeta), preserveExisting: preserve)
                    XCTAssertEqual(mergedHashes, Hashes.from(canonical), "Hash merge: \(ctx)")

                    let novel = Hashes.filterNovelFields(existing: existingHashes, incoming: incomingMeta, preserveExisting: preserve)
                    XCTAssertEqual(novel != nil, canonical != existingMeta, "Novelty: \(ctx)")

                    if let novel {
                        XCTAssertEqual(ReviewSubmissionMetadata.merge(existing: existingMeta, incoming: novel, preserveExisting: preserve), canonical)
                        XCTAssertEqual(Hashes.merge(existing: existingHashes, incoming: Hashes.from(novel), preserveExisting: preserve), mergedHashes)
                    }
                    XCTAssertNil(Hashes.filterNovelFields(existing: mergedHashes, incoming: incomingMeta, preserveExisting: preserve), "Retry: \(ctx)")
                }
            }
        }

        let legacyCodexOnly = Hashes(
            legacySession: try XCTUnwrap(Hashes.hashLegacySession(ref("codex"))),
            legacySessionHasIdentity: false
        )
        XCTAssertNil(Hashes.filterNovelFields(existing: legacyCodexOnly, incoming: meta(ref("claude-code", id: uuid2)), preserveExisting: true))
        XCTAssertEqual(
            Hashes.filterNovelFields(existing: legacyCodexOnly, incoming: meta(ref("codex", id: uuid1)), preserveExisting: true)?.session,
            ref("codex", id: uuid1)
        )
    }

    // MARK: - 3. Auto Promotion & Same-ID Follow-Up

    func testAutoPromotionAndFollowUpWithSameIDWithoutProviderPreservesCodexURLAndClaudeCommand() async throws {
        struct PromotionCase {
            let initial: ReviewSubmissionMetadata
            let followUps: [ReviewSubmissionMetadata]
            let agent: String
            let provider: String
            let id: String
            let codexURL: String?
            let claudeCmd: String?
            let forbidden: [String]
            let redundant: [ReviewSubmissionMetadata]
        }

        let cases: [PromotionCase] = [
            PromotionCase(
                initial: meta(agent: "Codex", session: ref(url: codexURL1)),
                followUps: [meta(title: "Rollout Plan v1", session: ref(id: uuid1))],
                agent: "Codex", provider: "codex", id: uuid1, codexURL: codexURL1, claudeCmd: nil,
                forbidden: ["codex", "codex://", uuid1, "Rollout Plan v1"],
                redundant: [
                    meta(title: "Rollout Plan v1", session: ref(id: uuid1)),
                    meta(ref(id: uuid1)), meta(ref("codex")), meta(ref(url: codexURL1))
                ]
            ),
            PromotionCase(
                initial: meta(agent: "Claude Code", session: ref("claude-code", id: uuid2)),
                followUps: [
                    meta(title: "Claude Rollout v1", session: ref(id: uuid2)),
                    meta(title: "Claude Rollout v2", session: ref(id: uuid2))
                ],
                agent: "Claude Code", provider: "claude-code", id: uuid2, codexURL: nil, claudeCmd: claudeCmd2,
                forbidden: ["claude", uuid2, "Claude Rollout v1", "Claude Rollout v2"],
                redundant: [
                    meta(title: "Claude Rollout v2", session: ref(id: uuid2)),
                    meta(ref(id: uuid2)), meta(ref("claude-code")), meta(ref("claude-code", id: uuid2))
                ]
            )
        ]

        var fixture = try await ReviewFixture.make(paths: ["plans/plan-a.md", "plans/plan-b.md"], baseEpoch: 1_750_100_000)
        let root = fixture.workspace
        defer { try? FileManager.default.removeItem(at: root) }

        for (index, item) in cases.enumerated() {
            let doc = fixture.docs[index]
            _ = try await fixture.apply(doc, item.initial, automatic: true)
            for followUp in item.followUps {
                let state = try await fixture.apply(doc, followUp)
                XCTAssertFalse(state.isAutomaticSubmission)
                XCTAssertEqual(state.submissionMetadata?.title, followUp.title)
                XCTAssertEqual(state.submissionMetadata?.agent, item.agent)
                assertSession(state.submissionMetadata?.session, provider: item.provider, id: item.id, codexURL: item.codexURL, claudeCommand: item.claudeCmd)
            }
            try fixture.assertReceiptOmits(item.forbidden, for: doc)
            try fixture.assertRedundant(item.redundant, for: doc)
        }
    }

    // MARK: - 4. Provider-First & ID-First End-to-End Combination

    func testProviderFirstThenIDOnlyAndViceVersaEndToEndWithReceiptIdempotence() async throws {
        struct CombineCase {
            let first: ReviewSessionReference
            let second: ReviewSessionReference
            let provider: String
            let id: String
            let codexURL: String?
            let claudeCmd: String?
            let forbidden: [String]
            let redundant: [ReviewSessionReference]
        }

        let cases: [CombineCase] = [
            CombineCase(
                first: ref("codex"), second: ref(id: uuid1),
                provider: "codex", id: uuid1, codexURL: codexURL1, claudeCmd: nil,
                forbidden: ["codex", uuid1],
                redundant: [ref("codex"), ref(id: uuid1), ref(url: codexURL1), ref("claude-code")]
            ),
            CombineCase(
                first: ref(id: uuid2), second: ref("claude-code"),
                provider: "claude-code", id: uuid2, codexURL: nil, claudeCmd: claudeCmd2,
                forbidden: ["claude", uuid2],
                redundant: [ref(id: uuid2), ref("claude-code"), ref("claude-code", id: uuid2), ref("codex")]
            )
        ]

        var fixture = try await ReviewFixture.make(paths: ["docs/doc-a.md", "docs/doc-b.md"], baseEpoch: 1_750_200_000)
        let root = fixture.workspace
        defer { try? FileManager.default.removeItem(at: root) }

        for (index, item) in cases.enumerated() {
            let doc = fixture.docs[index]
            _ = try await fixture.apply(doc, meta(item.first))
            let state = try await fixture.apply(doc, meta(item.second))
            assertSession(state.submissionMetadata?.session, provider: item.provider, id: item.id, codexURL: item.codexURL, claudeCommand: item.claudeCmd)
            try fixture.assertReceiptOmits(item.forbidden, for: doc)
            try fixture.assertRedundant(item.redundant.map { meta($0) }, for: doc)
        }
    }

    // MARK: - 5. Explicit-First Precedence Over Late Automatic Submissions

    func testExplicitPrecedenceProtectsProviderOnlyAndIDOnlyFromLateAutoOverrideOrCrossAssociation() async throws {
        var fixture = try await ReviewFixture.make(paths: ["docs/doc-a.md", "docs/doc-b.md", "docs/doc-c.md"], baseEpoch: 1_750_300_000)
        let root = fixture.workspace
        defer { try? FileManager.default.removeItem(at: root) }

        // Explicit provider-only blocks conflicting late auto, forwards only missing `agent`, then accepts compatible ID.
        let doc1 = fixture.docs[0]
        _ = try await fixture.apply(doc1, meta(title: "Explicit Plan", session: ref("codex")))
        try fixture.assertRedundant([meta(title: "Auto Override Title", session: ref("claude-code", id: uuid2))], for: doc1, automatic: true)

        let afterAgent = try await fixture.apply(
            doc1,
            meta(title: "Auto Override Title", agent: "Auto Agent", session: ref("claude-code", id: uuid2)),
            automatic: true
        )
        XCTAssertFalse(afterAgent.isAutomaticSubmission)
        XCTAssertEqual(afterAgent.submissionMetadata?.title, "Explicit Plan")
        XCTAssertEqual(afterAgent.submissionMetadata?.agent, "Auto Agent")
        assertSession(afterAgent.submissionMetadata?.session, provider: "codex", id: nil)

        let afterCompatibleID = try await fixture.apply(doc1, meta(ref(id: uuid1)), automatic: true)
        XCTAssertFalse(afterCompatibleID.isAutomaticSubmission)
        assertSession(afterCompatibleID.submissionMetadata?.session, provider: "codex", id: uuid1, codexURL: codexURL1)
        try fixture.assertReceiptOmits(["codex", "claude", uuid1, uuid2, "Explicit Plan", "Auto Agent"], for: doc1)

        // Explicit ID-only blocks different-ID late auto, accepts same-ID provider, then deduplicates retries.
        let doc2 = fixture.docs[1]
        _ = try await fixture.apply(doc2, meta(ref(id: uuid1)))
        try fixture.assertRedundant([meta(ref("codex", id: uuid2))], for: doc2, automatic: true)
        let enrichedID = try await fixture.apply(doc2, meta(ref("codex", id: uuid1)), automatic: true)
        XCTAssertFalse(enrichedID.isAutomaticSubmission)
        assertSession(enrichedID.submissionMetadata?.session, provider: "codex", id: uuid1, codexURL: codexURL1)
        try fixture.assertRedundant([meta(ref("codex", id: uuid1))], for: doc2, automatic: true)

        // Direct store check (bypassing queue filtering) preserves explicit provider-only on incompatible late auto.
        let doc3 = fixture.docs[2]
        _ = try await fixture.store.applyReviewRequest(
            documentID: doc3.id, expectedRevision: doc3.revision, at: fixture.nextDate(),
            metadata: meta(title: "Direct Explicit", session: ref("codex")), isAutomatic: false
        )
        let directOutcome = try await fixture.store.applyReviewRequest(
            documentID: doc3.id, expectedRevision: doc3.revision, at: fixture.nextDate(),
            metadata: meta(title: "Direct Auto", session: ref("claude-code", id: uuid2)), isAutomatic: true
        )
        guard case .alreadyRequested(let directState) = directOutcome else {
            return XCTFail("Expected .alreadyRequested for incompatible late auto against explicit provider-only.")
        }
        XCTAssertFalse(directState.isAutomaticSubmission)
        XCTAssertEqual(directState.submissionMetadata?.title, "Direct Explicit")
        assertSession(directState.submissionMetadata?.session, provider: "codex", id: nil)
    }

    // MARK: - 6. Incompatible ID Replacement, Provider Reassignment & Unsafe Inputs

    func testIncompatibleIDReplacementProviderReassignmentAndUnsafeInputs() async throws {
        var fixture = try await ReviewFixture.make(paths: ["docs/item-a.md"], baseEpoch: 1_750_400_000)
        let root = fixture.workspace
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = fixture.docs[0]

        _ = try await fixture.apply(doc, meta(title: "Safe Title", session: ref("codex", id: uuid1)))
        try fixture.assertRedundant(
            [
                meta(title: " \u{0000}\u{202E} ", session: ref(url: "https://evil.example/threads/\(uuid1)")),
                meta(ref("codex", id: uuid1, url: codexURL2)),
                meta(ref("codex", id: uuid1, url: "\(codexURL1)?inject=1")),
                meta(ref(id: "\(uuid1); rm -rf /")),
                meta(ref("bad provider!", id: uuid1)),
                meta(ref("claude-code", id: "../escape"))
            ],
            for: doc
        )

        let reassigned = try await fixture.apply(doc, meta(ref("claude-code", id: uuid1)))
        assertSession(reassigned.submissionMetadata?.session, provider: "claude-code", id: uuid1, claudeCommand: claudeCmd1)
        try fixture.assertReceiptOmits(["claude", "codex", uuid1, "Safe Title"], for: doc)
        try fixture.assertRedundant([meta(ref("claude-code", id: uuid1)), meta(ref(id: uuid1)), meta(ref("codex"))], for: doc)

        let replaced = try await fixture.apply(doc, meta(ref(id: uuid2)))
        assertSession(replaced.submissionMetadata?.session, provider: nil, id: uuid2)
        try fixture.assertRedundant([meta(ref(id: uuid2))], for: doc)

        let enriched = try await fixture.apply(doc, meta(ref("codex")))
        assertSession(enriched.submissionMetadata?.session, provider: "codex", id: uuid2, codexURL: codexURL2)
    }
}
