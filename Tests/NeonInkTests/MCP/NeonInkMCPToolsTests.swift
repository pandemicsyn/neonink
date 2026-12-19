import Foundation
import MCP
@testable import NeonInkCore
import Synchronization
import XCTest

/// Focused SDK tests for `NeonInkMCPTools`: all 11 tools, strict input validation,
/// explicit null handling, input bounds, structuredContent/text parity, error sanitization,
/// and the subscribable `neonink://libraries` resource.
final class NeonInkMCPToolsTests: XCTestCase {
    private let sampleLibraryID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let sampleRevision = String(repeating: "a", count: 64)

    // MARK: - Helpers

    private func connectClient(
        handler: any MCPToolHandler,
        configuration: MCPServerConfiguration = MCPServerConfiguration()
    ) async throws -> (MCP.Server, MCP.Client) {
        let server = try await NeonInkMCPTools.makeServer(handler: handler, configuration: configuration)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = MCP.Client(
            name: "neonink-sdk-tool-tests",
            version: "1.0.0",
            configuration: [.stateless(version: MCP.Version.v2026_07_28)]
        )
        try await client.connect(transport: clientTransport)
        return (server, client)
    }

    private func decodeToolPayloadText(_ result: MCP.CallTool.Result) throws -> [String: MCP.Value] {
        XCTAssertEqual(result.content.count, 1)
        let first = try XCTUnwrap(result.content.first)
        guard case .text(let text, _, _) = first else {
            XCTFail("Expected single text content block, got \(first)")
            return [:]
        }
        let decoded = try JSONDecoder().decode(MCP.Value.self, from: Data(text.utf8))
        return try XCTUnwrap(decoded.objectValue)
    }

    private func assertSuccessPayloadMatchesStructured(
        _ result: MCP.CallTool.Result,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> [String: MCP.Value] {
        XCTAssertFalse(result.isError, file: file, line: line)
        let textPayload = try decodeToolPayloadText(result)
        let structured = try XCTUnwrap(
            result.structuredContent?.objectValue,
            "Expected structuredContent on successful tool result.",
            file: file,
            line: line
        )
        XCTAssertEqual(structured, textPayload, file: file, line: line)
        return textPayload
    }

    // MARK: - All 11 Tools Dispatch & Wire Encoding

    func testAllElevenToolsDispatchAndReturnMatchingTextAndStructuredContent() async throws {
        let fake = FakeMCPToolHandler()
        let (server, client) = try await connectClient(handler: fake)
        defer { Task { await client.disconnect(); await server.stop() } }

        // 1. list_libraries
        let libsResult = try await client.callTool(name: "list_libraries")
        let libsPayload = try assertSuccessPayloadMatchesStructured(libsResult)
        let libs = try XCTUnwrap(libsPayload["libraries"]?.arrayValue)
        XCTAssertEqual(libs.count, 2)
        XCTAssertNil(libs[0].objectValue?["root_path"])
        XCTAssertEqual(libs[0].objectValue?["access_level"]?.stringValue, "read_write")

        // 2. list_documents
        let docsResult = try await client.callTool(name: "list_documents", arguments: [
            "library_id": .string(sampleLibraryID.uuidString.uppercased()),
            "path_prefix": .string("plans/"),
            "format": .string("markdown"),
            "limit": .int(25),
            "offset": .int(5)
        ])
        let docsPayload = try assertSuccessPayloadMatchesStructured(docsResult)
        XCTAssertEqual(docsPayload["library_id"]?.stringValue, sampleLibraryID.uuidString.lowercased())
        let firstDoc = try XCTUnwrap(docsPayload["documents"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(firstDoc["modified_at"]?.stringValue, "2025-12-19T10:40:00Z")
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.pathPrefix, "plans")
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.limit, 25)
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.offset, 5)

        // 3. search
        let searchResult = try await client.callTool(name: "search", arguments: [
            "query": .string("rollback"),
            "limit": .int(10)
        ])
        let searchPayload = try assertSuccessPayloadMatchesStructured(searchResult)
        XCTAssertEqual(searchPayload["query"]?.stringValue, "rollback")
        XCTAssertNil(fake.recordedCalls.search.last?.libraryID)
        XCTAssertEqual(fake.recordedCalls.search.last?.limit, 10)

        // 4. get_outline
        let outlineResult = try await client.callTool(name: "get_outline", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md")
        ])
        let outlinePayload = try assertSuccessPayloadMatchesStructured(outlineResult)
        XCTAssertEqual(outlinePayload["revision"]?.stringValue, sampleRevision)
        XCTAssertEqual(outlinePayload["sections"]?.arrayValue?.count, 2)

        // 5. read_document
        let readDocResult = try await client.callTool(name: "read_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "max_bytes": .int(4096)
        ])
        let readDocPayload = try assertSuccessPayloadMatchesStructured(readDocResult)
        XCTAssertEqual(readDocPayload["revision"]?.stringValue, sampleRevision)
        XCTAssertEqual(fake.recordedCalls.readDocument.last?.maxBytes, 4096)

        // 6. read_section
        let readSecResult = try await client.callTool(name: "read_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "section_id": .string("sec:\(sampleRevision):1"),
            "expected_revision": .string(sampleRevision)
        ])
        let readSecPayload = try assertSuccessPayloadMatchesStructured(readSecResult)
        XCTAssertEqual(readSecPayload["section_id"]?.stringValue, "sec:\(sampleRevision):1")
        XCTAssertEqual(fake.recordedCalls.readSection.last?.expectedRevision, sampleRevision)

        // 7. get_backlinks
        let backlinksResult = try await client.callTool(name: "get_backlinks", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "limit": .int(15)
        ])
        let backlinksPayload = try assertSuccessPayloadMatchesStructured(backlinksResult)
        XCTAssertEqual(backlinksPayload["backlinks"]?.arrayValue?.count, 1)
        XCTAssertEqual(fake.recordedCalls.getBacklinks.last?.limit, 15)

        // 8. create_document (default preview: true, then explicit preview: false)
        let createPreviewResult = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/new.md"),
            "content": .string("# New\n")
        ])
        let createPreviewPayload = try assertSuccessPayloadMatchesStructured(createPreviewResult)
        XCTAssertEqual(createPreviewPayload["preview"]?.boolValue, true)
        XCTAssertEqual(createPreviewPayload["applied"]?.boolValue, false)
        XCTAssertEqual(createPreviewPayload["previous_revision"], .null)
        XCTAssertEqual(fake.recordedCalls.createDocument.last?.preview, true)

        let createCommitResult = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/new.md"),
            "content": .string("# New\n"),
            "preview": .bool(false)
        ])
        let createCommitPayload = try assertSuccessPayloadMatchesStructured(createCommitResult)
        XCTAssertEqual(createCommitPayload["preview"]?.boolValue, false)
        XCTAssertEqual(createCommitPayload["applied"]?.boolValue, true)
        XCTAssertEqual(fake.recordedCalls.createDocument.last?.preview, false)

        // 9. update_section (default preview: true, then explicit preview: false)
        let updatePreviewResult = try await client.callTool(name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision),
            "section_id": .string("sec:\(sampleRevision):1"),
            "content": .string("## Rollout\n\nUpdated.\n")
        ])
        let updatePreviewPayload = try assertSuccessPayloadMatchesStructured(updatePreviewResult)
        XCTAssertEqual(updatePreviewPayload["preview"]?.boolValue, true)
        XCTAssertEqual(updatePreviewPayload["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.updateSection.last?.preview, true)

        _ = try await client.callTool(name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision),
            "section_id": .string("sec:\(sampleRevision):1"),
            "content": .string("## Rollout\n\nCommitted.\n"),
            "preview": .bool(false)
        ])
        XCTAssertEqual(fake.recordedCalls.updateSection.last?.preview, false)

        // 10. replace_report (default preview: true, then explicit preview: false)
        let replacePreviewResult = try await client.callTool(name: "replace_report", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "content": .string("<!doctype html><html><body>ok</body></html>")
        ])
        let replacePreviewPayload = try assertSuccessPayloadMatchesStructured(replacePreviewResult)
        XCTAssertEqual(replacePreviewPayload["preview"]?.boolValue, true)
        XCTAssertEqual(replacePreviewPayload["applied"]?.boolValue, false)
        XCTAssertEqual(replacePreviewPayload["format"]?.stringValue, "html")
        XCTAssertEqual(fake.recordedCalls.replaceReport.last?.preview, true)

        _ = try await client.callTool(name: "replace_report", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "content": .string("<!doctype html><html><body>v2</body></html>"),
            "preview": .bool(false)
        ])
        XCTAssertEqual(fake.recordedCalls.replaceReport.last?.preview, false)

        // 11. request_review
        let reviewResult = try await client.callTool(name: "request_review", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision)
        ])
        let reviewPayload = try assertSuccessPayloadMatchesStructured(reviewResult)
        XCTAssertEqual(reviewPayload["created"]?.boolValue, true)
        XCTAssertEqual(reviewPayload["status"]?.stringValue, "pending")
        XCTAssertEqual(reviewPayload["revision"]?.stringValue, sampleRevision)
    }

    // MARK: - Explicit Null Handling

    func testExplicitNullHandlingForOptionalAndRequiredToolArguments() async throws {
        let fake = FakeMCPToolHandler()
        let (server, client) = try await connectClient(handler: fake)
        defer { Task { await client.disconnect(); await server.stop() } }

        // Omitted arguments on tool with required fields returns recoverable isError: true
        let missingRequired = try await client.callTool(name: "read_document")
        XCTAssertTrue(missingRequired.isError)
        XCTAssertNil(missingRequired.structuredContent)
        XCTAssertEqual(
            try decodeToolPayloadText(missingRequired)["error"]?.objectValue?["code"]?.stringValue,
            "invalid_arguments"
        )

        // Optional fields explicitly set to null fall back cleanly to defaults
        let listDocsNullOpts = try await client.callTool(name: "list_documents", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path_prefix": .null,
            "format": .null,
            "limit": .null,
            "offset": .null
        ])
        XCTAssertFalse(listDocsNullOpts.isError)
        XCTAssertNil(fake.recordedCalls.listDocuments.last?.pathPrefix)
        XCTAssertNil(fake.recordedCalls.listDocuments.last?.format)
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.limit, 100)
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.offset, 0)

        let searchNullOpts = try await client.callTool(name: "search", arguments: [
            "query": .string("rollback"),
            "library_id": .null,
            "format": .null,
            "limit": .null
        ])
        XCTAssertFalse(searchNullOpts.isError)
        XCTAssertNil(fake.recordedCalls.search.last?.libraryID)
        XCTAssertNil(fake.recordedCalls.search.last?.format)
        XCTAssertEqual(fake.recordedCalls.search.last?.limit, 20)

        let readDocNullMax = try await client.callTool(name: "read_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "max_bytes": .null
        ])
        XCTAssertFalse(readDocNullMax.isError)
        XCTAssertNil(fake.recordedCalls.readDocument.last?.maxBytes)

        let readSecNullRev = try await client.callTool(name: "read_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "section_id": .string("sec:1"),
            "expected_revision": .null
        ])
        XCTAssertFalse(readSecNullRev.isError)
        XCTAssertNil(fake.recordedCalls.readSection.last?.expectedRevision)

        let backlinksNullLimit = try await client.callTool(name: "get_backlinks", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "limit": .null
        ])
        XCTAssertFalse(backlinksNullLimit.isError)
        XCTAssertEqual(fake.recordedCalls.getBacklinks.last?.limit, 50)

        // preview: null on all write tools defaults safely to preview: true (NEVER commits)
        let createNullPreview = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/null-preview.md"),
            "content": .string("# Preview\n"),
            "preview": .null
        ])
        let createNullPayload = try assertSuccessPayloadMatchesStructured(createNullPreview)
        XCTAssertEqual(createNullPayload["preview"]?.boolValue, true)
        XCTAssertEqual(createNullPayload["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.createDocument.last?.preview, true)

        let updateNullPreview = try await client.callTool(name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision),
            "section_id": .string("sec:1"),
            "content": .string("## Rollout\n"),
            "preview": .null
        ])
        let updateNullPayload = try assertSuccessPayloadMatchesStructured(updateNullPreview)
        XCTAssertEqual(updateNullPayload["preview"]?.boolValue, true)
        XCTAssertEqual(updateNullPayload["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.updateSection.last?.preview, true)

        let replaceNullPreview = try await client.callTool(name: "replace_report", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "content": .string("<html></html>"),
            "preview": .null
        ])
        let replaceNullPayload = try assertSuccessPayloadMatchesStructured(replaceNullPreview)
        XCTAssertEqual(replaceNullPayload["preview"]?.boolValue, true)
        XCTAssertEqual(replaceNullPayload["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.replaceReport.last?.preview, true)

        // Required tool arguments set to null are rejected with invalid_arguments
        let nullRequiredCases: [(String, [String: MCP.Value])] = [
            ("list_documents", ["library_id": .null]),
            ("search", ["query": .null]),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .null]),
            ("create_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/new.md"),
                "content": .null
            ]),
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/migration.md"),
                "expected_revision": .null
            ])
        ]
        for (toolName, args) in nullRequiredCases {
            let result = try await client.callTool(name: toolName, arguments: args)
            XCTAssertTrue(result.isError)
            XCTAssertNil(result.structuredContent)
            XCTAssertEqual(
                try decodeToolPayloadText(result)["error"]?.objectValue?["code"]?.stringValue,
                "invalid_arguments",
                "Expected invalid_arguments for null required field on '\(toolName)'"
            )
        }
    }

    // MARK: - Strict Validation & Input Bounds

    func testStrictInputValidationAndBoundsReturnRecoverableToolErrors() async throws {
        let limits = MCPInputLimits(
            maxMessageBytes: 64 * 1024,
            maxJSONDepth: 4,
            maxPathBytes: 64,
            maxQueryBytes: 32,
            maxSectionIDBytes: 32,
            maxContentBytes: 1024,
            maxListLimit: 50,
            maxListOffset: 10,
            maxSearchLimit: 10,
            maxBacklinksLimit: 10
        )
        let (server, client) = try await connectClient(
            handler: FakeMCPToolHandler(),
            configuration: MCPServerConfiguration(limits: limits)
        )
        defer { Task { await client.disconnect(); await server.stop() } }

        let deepObject: MCP.Value = .object([
            "a": .object(["b": .object(["c": .object(["d": .int(1)])])])
        ])

        let invalidToolCalls: [(String, [String: MCP.Value], String)] = [
            // Unknown argument on list_libraries
            ("list_libraries", ["unexpected": .bool(true)], "invalid_arguments"),
            // Deeply nested argument exceeding maxJSONDepth
            ("list_libraries", ["deep": deepObject], "invalid_arguments"),
            // Invalid UUID
            ("list_documents", ["library_id": .string("not-a-uuid")], "invalid_arguments"),
            // Limit & offset out of bounds or non-integer float
            ("list_documents", ["library_id": .string(sampleLibraryID.uuidString), "limit": .int(51)], "invalid_arguments"),
            ("list_documents", ["library_id": .string(sampleLibraryID.uuidString), "limit": .double(5.5)], "invalid_arguments"),
            ("list_documents", ["library_id": .string(sampleLibraryID.uuidString), "offset": .int(11)], "invalid_arguments"),
            ("search", ["query": .string("plan"), "limit": .int(11)], "invalid_arguments"),
            ("get_backlinks", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "limit": .int(11)
            ], "invalid_arguments"),
            ("read_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "max_bytes": .int(1025)
            ], "invalid_arguments"),
            // Path traversal and control character variants
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("../secret.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("a/../b.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("/etc/passwd.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("~/notes.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("a\\b.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("notes.md\n")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("notes.md\0")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("")], "invalid_path"),
            ("list_documents", ["library_id": .string(sampleLibraryID.uuidString), "path_prefix": .string("../outside")], "invalid_path"),
            // Unsupported file extension
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("notes.txt")], "unsupported_format"),
            // HTML passed to read_section / update_section (Markdown only)
            ("read_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("report.html"),
                "section_id": .string("sec:1")
            ], "unsupported_format"),
            ("update_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("report.html"),
                "expected_revision": .string(sampleRevision),
                "section_id": .string("sec:1"),
                "content": .string("## Heading\n")
            ], "unsupported_format"),
            // Markdown passed to replace_report (HTML only)
            ("replace_report", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(sampleRevision),
                "content": .string("<html></html>")
            ], "unsupported_format"),
            // Missing expected_revision on update_section / replace_report / request_review
            ("update_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "section_id": .string("sec:1"),
                "content": .string("## H\n")
            ], "invalid_arguments"),
            ("replace_report", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("report.html"),
                "content": .string("<html></html>")
            ], "invalid_arguments"),
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md")
            ], "invalid_arguments"),
            // Uppercase / malformed revision hex
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(String(repeating: "A", count: 64))
            ], "invalid_arguments"),
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string("abc123")
            ], "invalid_arguments"),
            // Non-boolean preview
            ("create_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "content": .string("# Hi"),
                "preview": .string("false")
            ], "invalid_arguments"),
            // Oversized content
            ("create_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "content": .string(String(repeating: "x", count: 1025))
            ], "payload_too_large"),
            // Oversized query (ASCII and multi-byte UTF-8)
            ("search", ["query": .string(String(repeating: "q", count: 33))], "payload_too_large"),
            ("search", ["query": .string(String(repeating: "é", count: 17))], "payload_too_large"),
            // Oversized path & section_id
            ("read_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string(String(repeating: "a", count: 62) + ".md")
            ], "payload_too_large"),
            ("read_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "section_id": .string(String(repeating: "s", count: 33))
            ], "payload_too_large"),
            // Empty whitespace query
            ("search", ["query": .string("   \t  ")], "invalid_arguments")
        ]

        for (toolName, args, expectedCode) in invalidToolCalls {
            let result = try await client.callTool(name: toolName, arguments: args)
            XCTAssertTrue(
                result.isError,
                "Expected isError: true for tool '\(toolName)' with args \(args)"
            )
            XCTAssertNil(result.structuredContent)
            let errorBody = try decodeToolPayloadText(result)["error"]?.objectValue
            XCTAssertEqual(
                errorBody?["code"]?.stringValue,
                expectedCode,
                "Expected error code '\(expectedCode)' for tool '\(toolName)' with args \(args)"
            )
        }
    }

    // MARK: - Error Sanitization

    func testConflictErrorIncludesCurrentRevisionAndUnexpectedLocalizedErrorIsSanitized() async throws {
        let conflictRevision = String(repeating: "f", count: 64)
        let conflictHandler = FakeMCPToolHandler(
            injectedError: MCPToolExecutionError(
                code: .conflict,
                message: "Revision mismatch; reread document before writing.",
                currentRevision: conflictRevision
            )
        )
        let (conflictServer, conflictClient) = try await connectClient(handler: conflictHandler)
        defer { Task { await conflictClient.disconnect(); await conflictServer.stop() } }

        let conflictResult = try await conflictClient.callTool(name: "request_review", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision)
        ])
        XCTAssertTrue(conflictResult.isError)
        XCTAssertNil(conflictResult.structuredContent)
        let conflictBody = try decodeToolPayloadText(conflictResult)["error"]?.objectValue
        XCTAssertEqual(conflictBody?["code"]?.stringValue, "conflict")
        XCTAssertEqual(conflictBody?["current_revision"]?.stringValue, conflictRevision)

        // Unexpected LocalizedError containing a private filesystem path must never leak onto the wire
        struct LeakyError: Error, LocalizedError {
            var errorDescription: String? {
                "Failed to read /Users/synthetic-user/PrivateDiary/secret.md"
            }
        }
        let (leakyServer, leakyClient) = try await connectClient(
            handler: FakeMCPToolHandler(injectedError: LeakyError())
        )
        defer { Task { await leakyClient.disconnect(); await leakyServer.stop() } }

        let sanitizedResult = try await leakyClient.callTool(name: "list_libraries")
        XCTAssertTrue(sanitizedResult.isError)
        XCTAssertNil(sanitizedResult.structuredContent)
        let errorPayload = try decodeToolPayloadText(sanitizedResult)
        let encoded = String(decoding: try JSONEncoder().encode(MCP.Value.object(errorPayload)), as: UTF8.self)
        XCTAssertFalse(encoded.contains("PrivateDiary"))
        XCTAssertFalse(encoded.contains("/Users/synthetic-user"))
        XCTAssertEqual(errorPayload["error"]?.objectValue?["code"]?.stringValue, "internal_error")

        // Resource read also sanitizes unexpected errors without leaking private paths
        do {
            _ = try await leakyClient.readResource(uri: NeonInkMCPTools.librariesResourceURI)
            XCTFail("Expected readResource to fail when handler throws.")
        } catch let error as MCP.MCPError {
            let description = error.localizedDescription
            XCTAssertFalse(description.contains("PrivateDiary"))
            XCTAssertFalse(description.contains("/Users/synthetic-user"))
        }
    }

    // MARK: - Subscribable neonink://libraries Resource

    func testLibrariesResourceReadsCurrentLibrariesAndDeliversSubscriptionUpdates() async throws {
        final class DynamicLibrariesHandler: MCPToolHandler, Sendable {
            private let state: Mutex<[MCPSharedLibrarySummary]>

            init(initial: [MCPSharedLibrarySummary]) {
                self.state = Mutex(initial)
            }

            func update(_ libraries: [MCPSharedLibrarySummary]) {
                state.withLock { $0 = libraries }
            }

            func listLibraries(_: MCPListLibrariesRequest) async throws -> MCPListLibrariesResponse {
                MCPListLibrariesResponse(libraries: state.withLock { $0 })
            }

            private func unimplemented() -> MCPToolExecutionError {
                MCPToolExecutionError(code: .internalError, message: "Not used in resource test.")
            }

            func listDocuments(_: MCPListDocumentsRequest) async throws -> MCPListDocumentsResponse { throw unimplemented() }
            func search(_: MCPSearchRequest) async throws -> MCPSearchResponse { throw unimplemented() }
            func getOutline(_: MCPGetOutlineRequest) async throws -> MCPGetOutlineResponse { throw unimplemented() }
            func readDocument(_: MCPReadDocumentRequest) async throws -> MCPReadDocumentResponse { throw unimplemented() }
            func readSection(_: MCPReadSectionRequest) async throws -> MCPReadSectionResponse { throw unimplemented() }
            func getBacklinks(_: MCPGetBacklinksRequest) async throws -> MCPGetBacklinksResponse { throw unimplemented() }
            func createDocument(_: MCPCreateDocumentRequest) async throws -> MCPWriteResponse { throw unimplemented() }
            func updateSection(_: MCPUpdateSectionRequest) async throws -> MCPWriteResponse { throw unimplemented() }
            func replaceReport(_: MCPReplaceReportRequest) async throws -> MCPWriteResponse { throw unimplemented() }
            func requestReview(_: MCPRequestReviewRequest) async throws -> MCPRequestReviewResponse { throw unimplemented() }
        }

        let firstLib = MCPSharedLibrarySummary(
            libraryID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            displayName: "Synthetic Alpha",
            accessLevel: .readOnly
        )
        let secondLib = MCPSharedLibrarySummary(
            libraryID: UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!,
            displayName: "Synthetic Beta",
            accessLevel: .readWrite
        )
        let handler = DynamicLibrariesHandler(initial: [firstLib])
        let (server, client) = try await connectClient(handler: handler)
        defer { Task { await client.disconnect(); await server.stop() } }

        // 1. resources/list exposes neonink://libraries
        let listed = try await client.listResources()
        XCTAssertEqual(listed.resources.map(\.uri), [NeonInkMCPTools.librariesResourceURI])
        XCTAssertEqual(listed.resources.first?.mimeType, "application/json")

        // 2. resources/read returns current shared libraries with no private data
        let initialRead = try await client.readResource(uri: NeonInkMCPTools.librariesResourceURI)
        XCTAssertEqual(initialRead.contents.count, 1)
        let initialContent = try XCTUnwrap(initialRead.contents.first)
        XCTAssertEqual(initialContent.uri, NeonInkMCPTools.librariesResourceURI)
        XCTAssertEqual(initialContent.mimeType, "application/json")
        guard case .text(let initialText) = initialContent.body else {
            XCTFail("Expected text resource body")
            return
        }
        let initialDecoded = try JSONDecoder().decode(MCPListLibrariesResponse.self, from: Data(initialText.utf8))
        XCTAssertEqual(initialDecoded.libraries, [firstLib])
        XCTAssertFalse(initialText.contains("root_path"))

        // 3. Unknown resource URI fails with resourceNotFound (-32602)
        do {
            _ = try await client.readResource(uri: "neonink://private")
            XCTFail("Expected resourceNotFound for unknown URI")
        } catch let error as MCP.MCPError {
            XCTAssertEqual(error.code, .invalidParams)
        }

        // 4. subscriptions/listen receives notifications/resources/updated for neonink://libraries
        actor NotificationBox {
            var received: [(uri: String, subscriptionID: MCP.ID?)] = []
            func append(uri: String, subscriptionID: MCP.ID?) {
                received.append((uri, subscriptionID))
            }
        }
        let box = NotificationBox()
        await client.addNotificationHandler(for: MCP.ResourceUpdatedNotification.self) { message in
            await box.append(uri: message.params.uri, subscriptionID: message.meta?.subscriptionID)
        }

        let subscription = try await client.listen(
            for: .init(resourceSubscriptions: [NeonInkMCPTools.librariesResourceURI])
        )
        defer { Task { await subscription.cancel() } }

        handler.update([firstLib, secondLib])
        // Unrelated URI must not be delivered to this listen stream; matching URI must be delivered.
        try await server.notify(MCP.ResourceUpdatedNotification.message(uri: "neonink://unrelated"))
        try await NeonInkMCPTools.notifyLibrariesUpdated(on: server)

        var matchedURIs: [String] = []
        for _ in 0..<50 {
            matchedURIs = await box.received
                .filter { $0.subscriptionID == subscription.id }
                .map(\.uri)
            if !matchedURIs.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(matchedURIs, [NeonInkMCPTools.librariesResourceURI])

        // 5. Re-reading neonink://libraries reflects the updated library grants
        let updatedRead = try await client.readResource(uri: NeonInkMCPTools.librariesResourceURI)
        guard case .text(let updatedText) = try XCTUnwrap(updatedRead.contents.first?.body) else {
            XCTFail("Expected text resource body after update")
            return
        }
        let updatedDecoded = try JSONDecoder().decode(MCPListLibrariesResponse.self, from: Data(updatedText.utf8))
        XCTAssertEqual(updatedDecoded.libraries, [firstLib, secondLib])
    }

    func testStatelessHTTPToolCallEnvelopeAndLiveHandlerFailClosedByDefault() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("neonink-mcp-tools-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stateURL = tempDir.appendingPathComponent("state.json", isDirectory: false)
        let liveHandler = MCPLiveToolHandler(stateURL: stateURL)
        let server = try await NeonInkMCPTools.makeServer(handler: liveHandler)
        let transport = MCP.StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let callBody: MCP.Value = .object([
            "jsonrpc": .string("2.0"),
            "id": .int(1),
            "method": .string(MCP.CallTool.name),
            "params": .object([
                "name": .string("list_libraries"),
                "arguments": .object([:]),
                "_meta": .object([
                    MCP.MetaKey.protocolVersion: .string(MCP.Version.v2026_07_28),
                    MCP.MetaKey.clientCapabilities: .object([:])
                ])
            ])
        ])
        let httpReq = MCP.HTTPRequest(
            method: "POST",
            headers: [
                MCP.HTTPHeaderName.contentType: "application/json",
                MCP.HTTPHeaderName.accept: "application/json, text/event-stream",
                MCP.HTTPHeaderName.protocolVersion: MCP.Version.v2026_07_28,
                MCP.HTTPHeaderName.mcpMethod: MCP.CallTool.name,
                MCP.HTTPHeaderName.mcpName: "list_libraries"
            ],
            body: try JSONEncoder().encode(callBody),
            path: "/mcp"
        )
        let httpResp = await transport.handleRequest(httpReq)
        XCTAssertEqual(httpResp.statusCode, 200)

        let envelope = try JSONDecoder().decode(MCP.Value.self, from: try XCTUnwrap(httpResp.bodyData))
        let result = try XCTUnwrap(envelope.objectValue?["result"]?.objectValue)
        XCTAssertEqual(result["resultType"]?.stringValue, "complete")
        XCTAssertEqual(
            result["_meta"]?.objectValue?[MCP.MetaKey.serverInfo]?.objectValue?["name"]?.stringValue,
            MCPServerInfo.defaultName
        )
        XCTAssertEqual(result["structuredContent"]?.objectValue?["libraries"]?.arrayValue, [])
        let text = try XCTUnwrap(result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        XCTAssertEqual(text, "{\"libraries\":[]}")

        // Accessing an unshared library fails closed with access_denied and does not create state.json.
        let deniedBody: MCP.Value = .object([
            "jsonrpc": .string("2.0"),
            "id": .int(2),
            "method": .string(MCP.CallTool.name),
            "params": .object([
                "name": .string("list_documents"),
                "arguments": .object(["library_id": .string(sampleLibraryID.uuidString)]),
                "_meta": .object([
                    MCP.MetaKey.protocolVersion: .string(MCP.Version.v2026_07_28),
                    MCP.MetaKey.clientCapabilities: .object([:])
                ])
            ])
        ])
        let deniedReq = MCP.HTTPRequest(
            method: "POST",
            headers: [
                MCP.HTTPHeaderName.contentType: "application/json",
                MCP.HTTPHeaderName.accept: "application/json, text/event-stream",
                MCP.HTTPHeaderName.protocolVersion: MCP.Version.v2026_07_28,
                MCP.HTTPHeaderName.mcpMethod: MCP.CallTool.name,
                MCP.HTTPHeaderName.mcpName: "list_documents"
            ],
            body: try JSONEncoder().encode(deniedBody),
            path: "/mcp"
        )
        let deniedResp = await transport.handleRequest(deniedReq)
        XCTAssertEqual(deniedResp.statusCode, 200)
        let deniedEnvelope = try JSONDecoder().decode(MCP.Value.self, from: try XCTUnwrap(deniedResp.bodyData))
        let deniedResult = try XCTUnwrap(deniedEnvelope.objectValue?["result"]?.objectValue)
        XCTAssertEqual(deniedResult["isError"]?.boolValue, true)
        let deniedText = try XCTUnwrap(deniedResult["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let deniedPayload = try JSONDecoder().decode(MCP.Value.self, from: Data(deniedText.utf8))
        XCTAssertEqual(deniedPayload.objectValue?["error"]?.objectValue?["code"]?.stringValue, "access_denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }
}
