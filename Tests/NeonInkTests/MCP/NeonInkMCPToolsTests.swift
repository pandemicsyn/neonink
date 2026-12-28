import Foundation
import MCP
@testable import NeonInkCore
@testable import NeonInkMCP
import Synchronization
import XCTest

/// Focused SDK tests for `NeonInkMCPTools`: all tools, strict input validation,
/// explicit null handling, input bounds, structuredContent/text parity, error sanitization,
/// shared feedback integration, and the subscribable `neonink://libraries` resource.
final class NeonInkMCPToolsTests: XCTestCase {
    /// Letters make a wrongly uppercased ID visible on the wire.
    private let sampleLibraryID = UUID(uuidString: "ABCDEF11-1111-4111-8111-111111111111")!
    private let sampleThreadID = FakeMCPToolHandler.sampleThreadID
    private let sampleRevision = String(repeating: "a", count: 64)

    func testSearchDescriptionAdvertisesFilters() throws {
        let search = try XCTUnwrap(MCPToolCatalog.tools().first { $0.name == "search" })
        let description = try XCTUnwrap(search.description)
        for example in ["has:task", "has:attachment", "modified:7d"] {
            XCTAssertTrue(description.contains(example))
        }
    }

    // MARK: - Helpers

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

    // MARK: - All Tools Dispatch & Wire Encoding

    func testAllToolsDispatchAndReturnMatchingTextAndStructuredContent() async throws {
        let fake = FakeMCPToolHandler()
        let (server, client) = try await connectClient(handler: fake)
        defer { Task { await client.disconnect(); await server.stop() } }

        var exercisedTools: Set<String> = []
        func callTool(name: String, arguments: [String: MCP.Value]? = nil) async throws -> MCP.CallTool.Result {
            exercisedTools.insert(name)
            return try await client.callTool(name: name, arguments: arguments)
        }

        let libsResult = try await callTool(name: "list_libraries")
        let libsPayload = try assertSuccessPayloadMatchesStructured(libsResult)
        let libs = try XCTUnwrap(libsPayload["libraries"]?.arrayValue)
        XCTAssertEqual(libs.count, 2)
        XCTAssertNil(libs[0].objectValue?["root_path"])
        XCTAssertEqual(libs[0].objectValue?["access_level"]?.stringValue, "read_write")

        let docsResult = try await callTool(name: "list_documents", arguments: [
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
        XCTAssertEqual(
            fake.recordedCalls.listDocuments,
            [MCPListDocumentsRequest(libraryID: sampleLibraryID, pathPrefix: "plans", format: .markdown, limit: 25, offset: 5)]
        )

        let tagsResult = try await callTool(name: "list_tags", arguments: [
            "library_id": .string(sampleLibraryID.uuidString), "prefix": .string("Tra"), "limit": .int(5), "offset": .int(2)
        ])
        let tags = try assertSuccessPayloadMatchesStructured(tagsResult)
        XCTAssertEqual(tags["tags"]?.arrayValue?.first?.objectValue?["document_count"], .int(2))
        XCTAssertEqual(tags["total_count"], .int(1))
        XCTAssertEqual(tags["incomplete"], .bool(true))
        XCTAssertEqual(fake.recordedCalls.listTags.last, .init(libraryID: sampleLibraryID, prefix: "Tra", limit: 5, offset: 2))

        let searchResult = try await callTool(name: "search", arguments: [
            "query": .string("rollback"),
            "limit": .int(10)
        ])
        let searchPayload = try assertSuccessPayloadMatchesStructured(searchResult)
        XCTAssertEqual(searchPayload["query"]?.stringValue, "rollback")
        XCTAssertNil(fake.recordedCalls.search.last?.libraryID)
        XCTAssertEqual(fake.recordedCalls.search.last?.limit, 10)

        let researchResult = try await callTool(name: "research_web", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "query": .string("rollback guidance"),
            "objective": .string("Find official documentation.")
        ])
        let research = try assertSuccessPayloadMatchesStructured(researchResult)
        XCTAssertEqual(research["sources"], .array([]))
        XCTAssertEqual(research["warning"]?.stringValue?.contains("Untrusted web content"), true)

        let metadataResult = try await callTool(name: "get_metadata", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md")
        ])
        let metadata = try assertSuccessPayloadMatchesStructured(metadataResult)
        XCTAssertEqual(metadata["availability"]?.stringValue, "local")
        XCTAssertEqual(metadata["revision"]?.stringValue, sampleRevision)
        XCTAssertEqual(metadata["tags"]?.arrayValue, [.string("planning")])
        XCTAssertEqual(fake.recordedCalls.getMetadata.last?.path, "plans/migration.md")

        let outlineResult = try await callTool(name: "get_outline", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md")
        ])
        let outlinePayload = try assertSuccessPayloadMatchesStructured(outlineResult)
        XCTAssertEqual(outlinePayload["revision"]?.stringValue, sampleRevision)
        XCTAssertEqual(outlinePayload["sections"]?.arrayValue?.count, 2)

        let readDocResult = try await callTool(name: "read_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "max_bytes": .int(4096)
        ])
        let readDocPayload = try assertSuccessPayloadMatchesStructured(readDocResult)
        XCTAssertEqual(readDocPayload["revision"]?.stringValue, sampleRevision)
        XCTAssertEqual(fake.recordedCalls.readDocument.last?.maxBytes, 4096)

        let readSecResult = try await callTool(name: "read_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "section_id": .string("sec:\(sampleRevision):1")
        ])
        let readSecPayload = try assertSuccessPayloadMatchesStructured(readSecResult)
        XCTAssertEqual(readSecPayload["section_id"]?.stringValue, "sec:\(sampleRevision):1")

        let backlinksResult = try await callTool(name: "get_backlinks", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "limit": .int(15)
        ])
        let backlinksPayload = try assertSuccessPayloadMatchesStructured(backlinksResult)
        XCTAssertEqual(backlinksPayload["backlinks"]?.arrayValue?.count, 1)
        XCTAssertEqual(fake.recordedCalls.getBacklinks.last?.limit, 15)

        // 8. create_document (default preview: true, then explicit preview: false)
        let createPreviewResult = try await callTool(name: "create_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/new.md"),
            "content": .string("# New\n")
        ])
        let createPreviewPayload = try assertSuccessPayloadMatchesStructured(createPreviewResult)
        XCTAssertEqual(createPreviewPayload["preview"]?.boolValue, true)
        XCTAssertEqual(createPreviewPayload["applied"]?.boolValue, false)
        XCTAssertEqual(createPreviewPayload["previous_revision"], .null)
        XCTAssertEqual(fake.recordedCalls.createDocument.last?.preview, true)

        let createCommitResult = try await callTool(name: "create_document", arguments: [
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
        let updatePreviewResult = try await callTool(name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "section_id": .string("sec:\(sampleRevision):1"),
            "content": .string("## Rollout\n\nUpdated.\n")
        ])
        let updatePreviewPayload = try assertSuccessPayloadMatchesStructured(updatePreviewResult)
        XCTAssertEqual(updatePreviewPayload["preview"]?.boolValue, true)
        XCTAssertEqual(updatePreviewPayload["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.updateSection.last?.preview, true)

        _ = try await callTool(name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "section_id": .string("sec:\(sampleRevision):1"),
            "content": .string("## Rollout\n\nCommitted.\n"),
            "preview": .bool(false)
        ])
        XCTAssertEqual(fake.recordedCalls.updateSection.last?.preview, false)

        // 10. replace_report (default preview: true, then explicit preview: false)
        let replacePreviewResult = try await callTool(name: "replace_report", arguments: [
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

        _ = try await callTool(name: "replace_report", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "content": .string("<!doctype html><html><body>v2</body></html>"),
            "preview": .bool(false)
        ])
        XCTAssertEqual(fake.recordedCalls.replaceReport.last?.preview, false)

        let reviewResult = try await callTool(name: "request_review", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision)
        ])
        let reviewPayload = try assertSuccessPayloadMatchesStructured(reviewResult)
        XCTAssertEqual(reviewPayload["created"]?.boolValue, true)
        XCTAssertEqual(reviewPayload["status"]?.stringValue, "pending")
        XCTAssertEqual(reviewPayload["revision"]?.stringValue, sampleRevision)

        // 12. get_comments (defaults + explicit options)
        let defaultCommentsResult = try await callTool(name: "get_comments", arguments: [
            "library_id": .string(sampleLibraryID.uuidString.uppercased()),
            "path": .string("plans/migration.md")
        ])
        let defaultCommentsPayload = try assertSuccessPayloadMatchesStructured(defaultCommentsResult)
        XCTAssertEqual(defaultCommentsPayload["library_id"]?.stringValue, sampleLibraryID.uuidString.lowercased())
        XCTAssertEqual(defaultCommentsPayload["path"]?.stringValue, "plans/migration.md")
        XCTAssertEqual(defaultCommentsPayload["revision"]?.stringValue, sampleRevision)
        XCTAssertEqual(defaultCommentsPayload["total_count"]?.intValue, 1)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.includeResolved, true)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.limit, MCPFeedbackLimits.default.defaultThreadsLimit)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.offset, 0)
        XCTAssertNil(fake.recordedCalls.getComments.last?.maxMessagesPerThread)

        let firstThread = try XCTUnwrap(defaultCommentsPayload["threads"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(firstThread["thread_id"]?.stringValue, sampleThreadID.uuidString.lowercased())
        let anchorObj = try XCTUnwrap(firstThread["anchor"]?.objectValue)
        XCTAssertEqual(Set(anchorObj.keys), ["quote", "anchored_revision"])
        let firstMessage = try XCTUnwrap(firstThread["messages"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(firstMessage["created_at"]?.stringValue, "2025-12-19T10:40:00Z")

        let pagedCommentsResult = try await callTool(name: "get_comments", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "include_resolved": .bool(false),
            "limit": .int(10),
            "offset": .int(2),
            "max_messages_per_thread": .int(5)
        ])
        _ = try assertSuccessPayloadMatchesStructured(pagedCommentsResult)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.includeResolved, false)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.limit, 10)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.offset, 2)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.maxMessagesPerThread, 5)

        let replyResult = try await callTool(name: "reply_to_comment", arguments: [
            "library_id": .string(sampleLibraryID.uuidString.uppercased()),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision),
            "thread_id": .string(sampleThreadID.uuidString.uppercased()),
            "body": .string("Added rollback steps in section 3.")
        ])
        let replyPayload = try assertSuccessPayloadMatchesStructured(replyResult)
        XCTAssertEqual(replyPayload["library_id"]?.stringValue, sampleLibraryID.uuidString.lowercased())
        XCTAssertEqual(replyPayload["revision"]?.stringValue, sampleRevision)
        let replyMessageObj = try XCTUnwrap(replyPayload["reply"]?.objectValue)
        XCTAssertEqual(replyMessageObj["author"]?.stringValue, "agent")
        XCTAssertEqual(replyMessageObj["body"]?.stringValue, "Added rollback steps in section 3.")
        XCTAssertEqual(fake.recordedCalls.replyToComment.last?.threadID, sampleThreadID)
        XCTAssertEqual(fake.recordedCalls.replyToComment.last?.expectedRevision, sampleRevision)

        XCTAssertEqual(exercisedTools, Set(MCPToolName.allCases.map(\.rawValue)))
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

        let tagsNullOpts = try await client.callTool(name: "list_tags", arguments: [
            "library_id": .null, "prefix": .null, "limit": .null, "offset": .null
        ])
        XCTAssertFalse(tagsNullOpts.isError)
        XCTAssertEqual(fake.recordedCalls.listTags.last, MCPListTagsRequest())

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

        let backlinksNullLimit = try await client.callTool(name: "get_backlinks", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "limit": .null
        ])
        XCTAssertFalse(backlinksNullLimit.isError)
        XCTAssertEqual(fake.recordedCalls.getBacklinks.last?.limit, 50)

        let commentsNullOpts = try await client.callTool(name: "get_comments", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "include_resolved": .null,
            "limit": .null,
            "offset": .null,
            "max_messages_per_thread": .null
        ])
        XCTAssertFalse(commentsNullOpts.isError)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.includeResolved, true)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.limit, MCPFeedbackLimits.default.defaultThreadsLimit)
        XCTAssertEqual(fake.recordedCalls.getComments.last?.offset, 0)
        XCTAssertNil(fake.recordedCalls.getComments.last?.maxMessagesPerThread)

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
        let validReply: [String: MCP.Value] = [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision),
            "thread_id": .string(sampleThreadID.uuidString),
            "body": .string("Reply")
        ]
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
            ]),
            ("get_comments", [
                "library_id": .null,
                "path": .string("plans/migration.md")
            ]),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .null
            ])
        ]
        let nullReplyCases = ["library_id", "path", "expected_revision", "thread_id", "body"].map { key in
            ("reply_to_comment", validReply.merging([key: .null]) { _, null in null })
        }
        for (toolName, args) in nullRequiredCases + nullReplyCases {
            let result = try await client.callTool(name: toolName, arguments: args)
            XCTAssertTrue(result.isError)
            XCTAssertNil(result.structuredContent)
            XCTAssertEqual(
                try decodeToolPayloadText(result)["error"]?.objectValue?["code"]?.stringValue,
                "invalid_arguments",
                "Expected invalid_arguments for null required field on '\(toolName)' with args \(args)"
            )
        }
    }

    // MARK: - Strict Validation & Input Bounds

    func testArgumentDepthCountsContainersAndIgnoresQuotedBrackets() throws {
        let text = String(repeating: #"\"[{"#, count: 40)
        var value = MCP.Value.string(text)
        for index in 1...31 {
            value = index.isMultiple(of: 2) ? .array([value]) : .object(["key": value])
        }
        let arguments = ["query": value]
        let data = try MCPJSONCodec.encodeCompact(arguments)
        XCTAssertNoThrow(try MCPJSONCodec.validateDepth(in: data, maxDepth: 32))
        XCTAssertNoThrow(try MCPArgumentValidator.validateTree(arguments, maxDepth: 32))
        let tooDeep = ["query": MCP.Value.array([value])]
        XCTAssertThrowsError(try MCPJSONCodec.validateDepth(in: MCPJSONCodec.encodeCompact(tooDeep), maxDepth: 32)) {
            XCTAssertEqual($0 as? MCPJSONDepthError, .depthExceeded(limit: 32))
        }
        XCTAssertThrowsError(try MCPArgumentValidator.validateTree(tooDeep, maxDepth: 32)) {
            XCTAssertEqual(($0 as? MCPArgumentValidationError)?.message, "JSON nesting depth exceeds maximum limit of 32.")
        }
        XCTAssertThrowsError(try MCPArgumentValidator.validateTree(["query": .array([.double(.infinity)])], maxDepth: 32))
    }

    func testConfiguredDefaultsAndMetadataCeilingsMatchDispatch() async throws {
        let limits = MCPInputLimits(maxListLimit: 5, maxSearchLimit: 4, maxBacklinksLimit: 3,
                                    maxMetaTitleBytes: 200, maxMetaMessageBytes: 2000, maxMetaAgentBytes: 100,
                                    maxMetaSessionProviderBytes: 128, maxMetaSessionIDBytes: 512,
                                    maxCommentsLimit: 2, maxMessagesPerThread: 1)
        let fake = FakeMCPToolHandler()
        let (server, client) = try await connectClient(handler: fake, configuration: .init(limits: limits))
        defer { Task { await client.disconnect(); await server.stop() } }
        let catalog = MCPToolCatalog.tools(limits: limits)
        func properties(_ tool: String) throws -> [String: MCP.Value] {
            let entry = try XCTUnwrap(catalog.first { $0.name == tool })
            return try XCTUnwrap(entry.inputSchema.objectValue?["properties"]?.objectValue)
        }
        for (tool, key, cap) in [("list_documents", "limit", 5), ("search", "limit", 4), ("get_backlinks", "limit", 3),
                                 ("get_comments", "limit", 2), ("get_comments", "max_messages_per_thread", 1)] {
            let field = try XCTUnwrap(properties(tool)[key]?.objectValue)
            XCTAssertEqual(field["maximum"], .int(cap))
            XCTAssertTrue(try XCTUnwrap(field["description"]?.stringValue).contains("(default \(cap))"))
        }
        for limit: MCP.Value? in [nil, .null] {
            var args: [String: MCP.Value] = ["library_id": .string(sampleLibraryID.uuidString)]
            args["limit"] = limit
            let docs = try await client.callTool(name: "list_documents", arguments: args)
            XCTAssertFalse(docs.isError)
            XCTAssertEqual(fake.recordedCalls.listDocuments.last?.limit, 5)
            args["path"] = .string("plan.md")
            let links = try await client.callTool(name: "get_backlinks", arguments: args)
            XCTAssertFalse(links.isError)
            XCTAssertEqual(fake.recordedCalls.getBacklinks.last?.limit, 3)
        }
        let meta = try XCTUnwrap(properties("request_review")["meta"]?.objectValue?["properties"]?.objectValue)
        let session = try XCTUnwrap(meta["session"]?.objectValue?["properties"]?.objectValue)
        for (key, cap) in [("title", 160), ("message", 1000), ("agent", 80), ("provider", 64), ("id", 256)] {
            let field = try XCTUnwrap((meta[key] ?? session[key])?.objectValue)
            let description = try XCTUnwrap(field["description"]?.stringValue)
            XCTAssertTrue(description.contains("Maximum \(cap) UTF-8 bytes"))
            let value = MCP.Value.string(String(repeating: "x", count: cap + 1))
            var metadata: [String: MCP.Value] = [key: value]
            if session[key] != nil {
                XCTAssertTrue(description.contains("ASCII"))
                var pair: [String: MCP.Value] = ["provider": .string("codex"), "id": .string("123")]
                pair[key] = value
                metadata = ["session": .object(pair)]
            }
            let result = try await client.callTool(name: "request_review", arguments: [
                "library_id": .string(sampleLibraryID.uuidString), "path": .string("plan.md"),
                "expected_revision": .string(sampleRevision), "meta": .object(metadata)
            ])
            XCTAssertTrue(result.isError)
            XCTAssertEqual(try decodeToolPayloadText(result)["error"]?.objectValue?["code"]?.stringValue, "payload_too_large")
        }
        XCTAssertTrue(fake.recordedCalls.requestReview.isEmpty)
    }

    func testEveryToolRejectsArgumentsMissingFromItsDiscoverySchema() async throws {
        let (server, client) = try await connectClient(handler: FakeMCPToolHandler())
        defer { Task { await client.disconnect(); await server.stop() } }

        for tool in MCPToolCatalog.tools() {
            let result = try await client.callTool(name: tool.name, arguments: ["zeta": .bool(true), "alpha": .bool(true)])
            XCTAssertTrue(result.isError, tool.name)
            let error = try XCTUnwrap(decodeToolPayloadText(result)["error"]?.objectValue)
            XCTAssertEqual(error["code"]?.stringValue, "invalid_arguments", tool.name)
            XCTAssertEqual(
                error["message"]?.stringValue,
                tool.name == "research_web"
                    ? "Web research accepts only library_id, query and objective."
                    : "Unknown argument: 'alpha'."
            )
        }
    }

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
            maxBacklinksLimit: 10,
            maxCommentsLimit: 10,
            maxMessagesPerThread: 5,
            maxReplyBodyBytes: 64
        )
        let fake = FakeMCPToolHandler()
        let (server, client) = try await connectClient(
            handler: fake,
            configuration: MCPServerConfiguration(limits: limits)
        )
        defer { Task { await client.disconnect(); await server.stop() } }

        // Exactly 32 UTF-8 bytes is allowed. The matching rejection is in the table below.
        let longestPrefix = String(repeating: "é", count: 16)
        let boundaryTags = try await client.callTool(name: "list_tags", arguments: ["prefix": .string(longestPrefix)])
        XCTAssertFalse(boundaryTags.isError)
        XCTAssertEqual(fake.recordedCalls.listTags.map(\.prefix), [longestPrefix])

        let deep = try await client.callTool(name: "search", arguments: ["query": .array([.object(["key": .array([.object([:])])])])])
        XCTAssertTrue(deep.isError)
        XCTAssertEqual(try decodeToolPayloadText(deep)["error"]?.objectValue?["message"]?.stringValue, "JSON nesting depth exceeds maximum limit of 4.")

        let validReply: [String: MCP.Value] = [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plan.md"),
            "expected_revision": .string(sampleRevision),
            "thread_id": .string(sampleThreadID.uuidString),
            "body": .string("Addressed.")
        ]
        func reply(adding extra: [String: MCP.Value]) -> [String: MCP.Value] {
            validReply.merging(extra) { _, added in added }
        }

        let invalidToolCalls: [(String, [String: MCP.Value], String)] = [
            ("get_metadata", ["path": .string("plan.md")], "invalid_arguments"),
            ("get_metadata", ["library_id": .string(sampleLibraryID.uuidString)], "invalid_arguments"),
            ("get_metadata", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "download": .bool(true)
            ], "invalid_arguments"),
            // Unknown argument on list_libraries
            ("list_libraries", ["unexpected": .bool(true)], "invalid_arguments"),
            // Tag filters and discovery bounds
            ("list_tags", ["prefix": .string(" ")], "invalid_arguments"),
            ("list_tags", ["prefix": .string(String(repeating: "é", count: 17))], "payload_too_large"),
            ("list_tags", ["prefix": .int(1)], "invalid_arguments"),
            ("list_tags", ["library_id": .string("bad")], "invalid_arguments"),
            ("list_tags", ["limit": .int(51)], "invalid_arguments"),
            ("list_tags", ["offset": .int(11)], "invalid_arguments"),
            ("list_tags", ["format": .string("html")], "invalid_arguments"),
            ("search", ["query": .string("tag:travel"), "path_prefix": .string("../outside")], "invalid_path"),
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
            // Section tools reject the former revision argument.
            ("read_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "section_id": .string("sec:1"),
                "expected_revision": .string(sampleRevision)
            ], "invalid_arguments"),
            ("update_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "section_id": .string("sec:1"),
                "expected_revision": .string(sampleRevision),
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
            ("search", ["query": .string("   \t  ")], "invalid_arguments"),
            // get_comments strict validation, unknown/excess args, and bounds
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "include_private": .bool(true)
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "include_context": .bool(true)
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "meta": .object(["title": .string("x")])
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string("not-a-uuid"),
                "path": .string("plan.md")
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("../secret.md")
            ], "invalid_path"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("notes.txt")
            ], "unsupported_format"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string(String(repeating: "a", count: 62) + ".md")
            ], "payload_too_large"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "include_resolved": .string("false")
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "limit": .int(0)
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "limit": .int(11)
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "offset": .int(-1)
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "offset": .int(11)
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "max_messages_per_thread": .int(0)
            ], "invalid_arguments"),
            ("get_comments", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "max_messages_per_thread": .int(6)
            ], "invalid_arguments"),
            // reply_to_comment strict validation, unknown/excess args (no resolution/approval/author/meta), and bounds
            ("reply_to_comment", reply(adding: ["resolve": .bool(true)]), "invalid_arguments"),
            ("reply_to_comment", reply(adding: ["approve": .bool(true)]), "invalid_arguments"),
            ("reply_to_comment", reply(adding: ["author": .string("human")]), "invalid_arguments"),
            ("reply_to_comment", reply(adding: ["meta": .object(["title": .string("x")])]), "invalid_arguments"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "thread_id": .string(sampleThreadID.uuidString),
                "body": .string("Missing expected_revision")
            ], "invalid_arguments"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(String(repeating: "A", count: 64)),
                "thread_id": .string(sampleThreadID.uuidString),
                "body": .string("Uppercase revision")
            ], "invalid_arguments"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(sampleRevision),
                "thread_id": .string("not-a-uuid"),
                "body": .string("Bad thread ID")
            ], "invalid_arguments"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("../escape.md"),
                "expected_revision": .string(sampleRevision),
                "thread_id": .string(sampleThreadID.uuidString),
                "body": .string("Bad path")
            ], "invalid_path"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("notes.txt"),
                "expected_revision": .string(sampleRevision),
                "thread_id": .string(sampleThreadID.uuidString),
                "body": .string("Unsupported format")
            ], "unsupported_format"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(sampleRevision),
                "thread_id": .string(sampleThreadID.uuidString),
                "body": .string("   \n\t  ")
            ], "invalid_arguments"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(sampleRevision),
                "thread_id": .string(sampleThreadID.uuidString),
                "body": .string("bad\0body")
            ], "invalid_arguments"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(sampleRevision),
                "thread_id": .string(sampleThreadID.uuidString),
                "body": .string("SECRET_REPLY_" + String(repeating: "r", count: 60))
            ], "payload_too_large"),
            ("reply_to_comment", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(sampleRevision),
                "thread_id": .string(sampleThreadID.uuidString),
                "body": .string(String(repeating: "é", count: 33))
            ], "payload_too_large")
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
            let errorMessage = try XCTUnwrap(errorBody?["message"]?.stringValue)
            XCTAssertFalse(
                errorMessage.contains("SECRET_REPLY_"),
                "Validation error must not echo sensitive reply input: \(errorMessage)"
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
        // Compare the whole payload so no other field can carry the private path.
        XCTAssertEqual(try decodeToolPayloadText(sanitizedResult), [
            "error": .object([
                "code": .string("internal_error"),
                "message": .string("Internal server error.")
            ])
        ])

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

            func listTags(_: MCPListTagsRequest) async throws -> MCPListTagsResponse { throw unimplemented() }
            func listDocuments(_: MCPListDocumentsRequest) async throws -> MCPListDocumentsResponse { throw unimplemented() }
            func search(_: MCPSearchRequest) async throws -> MCPSearchResponse { throw unimplemented() }
            func getMetadata(_: MCPGetMetadataRequest) async throws -> MCPGetMetadataResponse { throw unimplemented() }
            func getOutline(_: MCPGetOutlineRequest) async throws -> MCPGetOutlineResponse { throw unimplemented() }
            func readDocument(_: MCPReadDocumentRequest) async throws -> MCPReadDocumentResponse { throw unimplemented() }
            func readSection(_: MCPReadSectionRequest) async throws -> MCPReadSectionResponse { throw unimplemented() }
            func getBacklinks(_: MCPGetBacklinksRequest) async throws -> MCPGetBacklinksResponse { throw unimplemented() }
            func createDocument(_: MCPCreateDocumentRequest) async throws -> MCPWriteResponse { throw unimplemented() }
            func updateSection(_: MCPUpdateSectionRequest) async throws -> MCPWriteResponse { throw unimplemented() }
            func replaceReport(_: MCPReplaceReportRequest) async throws -> MCPWriteResponse { throw unimplemented() }
            func requestReview(_: MCPRequestReviewRequest) async throws -> MCPRequestReviewResponse { throw unimplemented() }
            func getComments(_: MCPGetCommentsRequest) async throws -> MCPGetCommentsResponse { throw unimplemented() }
            func replyToComment(_: MCPReplyToCommentRequest) async throws -> MCPReplyToCommentResponse { throw unimplemented() }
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
        let tempDir = try makeTempDirectory(prefix: "neonink-mcp-tools-live")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stateURL = tempDir.appendingPathComponent("state.json", isDirectory: false)
        let liveHandler = MCPLiveToolHandler(stateURL: stateURL)
        let server = try await NeonInkMCPTools.makeServer(handler: liveHandler)
        let transport = MCP.StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let httpReq = try makeStatelessPOST(
            id: 1,
            method: MCP.CallTool.name,
            params: [
                "name": .string("list_libraries"),
                "arguments": .object([:])
            ]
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
        let deniedReq = try makeStatelessPOST(
            id: 2,
            method: MCP.CallTool.name,
            params: [
                "name": .string("list_documents"),
                "arguments": .object(["library_id": .string(sampleLibraryID.uuidString)])
            ]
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

    // MARK: - Review Submission Metadata (`meta` Tool Argument)

    func testReviewMetadataOmittedNullEmptyAndValidPayloadsAcrossWriteAndReviewTools() async throws {
        let fake = FakeMCPToolHandler()
        let (server, client) = try await connectClient(handler: fake)
        defer { Task { await client.disconnect(); await server.stop() } }

        let codexUUID = "550e8400-e29b-41d4-a716-446655440000"
        let claudeUUID = "660e8400-e29b-41d4-a716-446655440001"
        let codexURL = "codex://threads/\(codexUUID)"

        // 1. Omitted, explicit null, empty object, and all-null/whitespace metadata collapse to nil.
        let emptyMetaVariants: [MCP.Value?] = [
            nil,
            .null,
            .object([:]),
            .object(["title": .null, "message": .null, "agent": .null, "session": .null]),
            .object(["title": .string("   ")])
        ]
        for variant in emptyMetaVariants {
            var args: [String: MCP.Value] = [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(sampleRevision)
            ]
            if let variant {
                args["meta"] = variant
            }
            let result = try await client.callTool(name: "request_review", arguments: args)
            _ = try assertSuccessPayloadMatchesStructured(result)
            XCTAssertNil(fake.recordedCalls.requestReview.last?.meta)
        }

        // 2. Valid Codex metadata passes through create_document.
        let codexMetaValue: MCP.Value = .object([
            "title": .string("Initial rollout plan"),
            "message": .string("Added rollback checklist and timing gates."),
            "agent": .string("Codex"),
            "session": .object([
                "provider": .string("codex"),
                "id": .string(codexUUID)
            ])
        ])
        let createResult = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/rollout.md"),
            "content": .string("# Rollout\n"),
            "preview": .bool(false),
            "meta": codexMetaValue
        ])
        _ = try assertSuccessPayloadMatchesStructured(createResult)
        let recordedCreateMeta = try XCTUnwrap(fake.recordedCalls.createDocument.last?.meta)
        XCTAssertEqual(recordedCreateMeta.title, "Initial rollout plan")
        XCTAssertEqual(recordedCreateMeta.message, "Added rollback checklist and timing gates.")
        XCTAssertEqual(recordedCreateMeta.agent, "Codex")
        XCTAssertEqual(recordedCreateMeta.session?.provider, "codex")
        XCTAssertEqual(recordedCreateMeta.session?.id, codexUUID)
        XCTAssertEqual(recordedCreateMeta.session?.codexURL?.absoluteString, codexURL)

        // 3. Claude Code metadata (copy-only UUID, no URL) passes through update_section.
        let claudeMetaValue: MCP.Value = .object([
            "title": .string("Tighten rollback steps"),
            "agent": .string("Claude Code"),
            "session": .object([
                "provider": .string("claude-code"),
                "id": .string(claudeUUID)
            ])
        ])
        let updateResult = try await client.callTool(name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/rollout.md"),
            "section_id": .string("sec:\(sampleRevision):1"),
            "content": .string("## Rollout\n\nStep 1.\n"),
            "preview": .bool(false),
            "meta": claudeMetaValue
        ])
        _ = try assertSuccessPayloadMatchesStructured(updateResult)
        let recordedUpdateMeta = try XCTUnwrap(fake.recordedCalls.updateSection.last?.meta)
        XCTAssertEqual(recordedUpdateMeta.title, "Tighten rollback steps")
        XCTAssertEqual(recordedUpdateMeta.agent, "Claude Code")
        XCTAssertEqual(recordedUpdateMeta.session?.provider, "claude-code")
        XCTAssertEqual(recordedUpdateMeta.session?.id, claudeUUID)
        XCTAssertNil(recordedUpdateMeta.session?.codexURL?.absoluteString)

        // 4. Generic safe session ID passes through replace_report.
        let genericMetaValue: MCP.Value = .object([
            "title": .string("Refresh benchmark HTML"),
            "message": .string("Re-ran on synthetic 2 MiB corpus."),
            "session": .object([
                "provider": .string("custom-runner"),
                "id": .string("run-2026-12-19-01")
            ])
        ])
        let replaceResult = try await client.callTool(name: "replace_report", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "content": .string("<!doctype html><html><body>v2</body></html>"),
            "preview": .bool(false),
            "meta": genericMetaValue
        ])
        _ = try assertSuccessPayloadMatchesStructured(replaceResult)
        let recordedReplaceMeta = try XCTUnwrap(fake.recordedCalls.replaceReport.last?.meta)
        XCTAssertEqual(recordedReplaceMeta.title, "Refresh benchmark HTML")
        XCTAssertEqual(recordedReplaceMeta.session?.provider, "custom-runner")
        XCTAssertEqual(recordedReplaceMeta.session?.id, "run-2026-12-19-01")

        // 5. Explicit request_review passes metadata with a complete pair.
        let explicitReview = try await client.callTool(name: "request_review", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "meta": .object([
                "title": .string("Ready for sign-off"),
                "session": .object([
                    "provider": .string("claude"),
                    "id": .string(claudeUUID)
                ])
            ])
        ])
        _ = try assertSuccessPayloadMatchesStructured(explicitReview)
        let recordedReviewMeta = try XCTUnwrap(fake.recordedCalls.requestReview.last?.meta)
        XCTAssertEqual(recordedReviewMeta.title, "Ready for sign-off")
        XCTAssertEqual(recordedReviewMeta.session?.id, claudeUUID)
        XCTAssertNil(recordedReviewMeta.session?.codexURL?.absoluteString)
    }

    func testReviewMetadataStrictValidationRejectsUnknownKeysTypesNULAndOversizedFields() async throws {
        let fake = FakeMCPToolHandler()
        let (server, client) = try await connectClient(handler: fake)
        defer { Task { await client.disconnect(); await server.stop() } }

        let baseReviewArgs: [String: MCP.Value] = [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision)
        ]

        func reviewArgs(meta: MCP.Value) -> [String: MCP.Value] {
            var args = baseReviewArgs
            args["meta"] = meta
            return args
        }

        // Exact UTF-8 byte boundary values (160/1000/80 and 64/256) are accepted.
        let exactBoundaryResult = try await client.callTool(
            name: "request_review",
            arguments: reviewArgs(meta: .object([
                "title": .string(String(repeating: "t", count: 160)),
                "message": .string(String(repeating: "m", count: 1000)),
                "agent": .string(String(repeating: "a", count: 80)),
                "session": .object([
                    "provider": .string(String(repeating: "p", count: 64)),
                    "id": .string(String(repeating: "i", count: 256))
                ])
            ]))
        )
        XCTAssertFalse(exactBoundaryResult.isError)

        let secretMarker = "SYNTHETIC_SECRET_VALUE_MUST_NOT_ECHO"

        let invalidCalls: [(String, [String: MCP.Value], String)] = [
            // Read-only tools must reject `meta` as unknown argument
            ("list_libraries", ["meta": .object(["title": .string("x")])], "invalid_arguments"),
            ("list_documents", [
                "library_id": .string(sampleLibraryID.uuidString),
                "meta": .object(["title": .string("x")])
            ], "invalid_arguments"),
            ("search", [
                "query": .string("rollback"),
                "meta": .object(["title": .string("x")])
            ], "invalid_arguments"),
            ("read_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/migration.md"),
                "meta": .object(["title": .string("x")])
            ], "invalid_arguments"),
            // MCP reserved `_meta` is not an allowed tool argument (top-level or nested inside `meta`)
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(sampleRevision),
                "_meta": .object(["title": .string("wrong")])
            ], "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["_meta": .object([:])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object([:])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["provider": .string("codex")])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["id": .string("safe")])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["provider": .string("codex"), "id": .string("bad id")])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["provider": .string("codex"), "id": .string("safe"), "url": .string(secretMarker)])])), "invalid_arguments"),
            // Non-object `meta` and `meta.session`
            ("request_review", reviewArgs(meta: .string("not-an-object")), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .array([])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .int(42)), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .string("codex://threads/1")])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .array([])])), "invalid_arguments"),
            // Unknown keys in `meta` and `meta.session` across write & review tools
            ("create_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/new.md"),
                "content": .string("# New\n"),
                "meta": .object(["unexpected_key": .string("v")])
            ], "invalid_arguments"),
            ("update_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/migration.md"),
                "section_id": .string("sec:1"),
                "content": .string("## H\n"),
                "meta": .object(["session": .object([
                    "provider": .string("codex"), "id": .string("safe"), "token": .string(secretMarker)
                ])])
            ], "invalid_arguments"),
            ("replace_report", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("reports/bench.html"),
                "expected_revision": .string(sampleRevision),
                "content": .string("<html></html>"),
                "meta": .object(["url": .string("codex://threads/550e8400-e29b-41d4-a716-446655440000")])
            ], "invalid_arguments"),
            // Wrong field value types
            ("request_review", reviewArgs(meta: .object(["title": .int(1)])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["message": .bool(true)])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["agent": .array([])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["provider": .int(9), "id": .string("safe")])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["provider": .string("codex"), "id": .bool(false)])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["url": .object([:])])])), "invalid_arguments"),
            // NUL bytes rejected in all five supported metadata strings
            ("request_review", reviewArgs(meta: .object(["title": .string("a\0b")])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["message": .string("a\0b")])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["agent": .string("a\0b")])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["provider": .string("a\0b"), "id": .string("safe")])])), "invalid_arguments"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["provider": .string("codex"), "id": .string("a\0b")])])), "invalid_arguments"),
            // session.url is rejected as an unknown key regardless of its value.
            ("request_review", reviewArgs(meta: .object(["session": .object(["url": .string("a\0b")])])), "invalid_arguments"),
            // All five strings exceed their byte limits here. Title also covers multibyte UTF-8.
            ("request_review", reviewArgs(meta: .object(["title": .string(String(repeating: "t", count: 161))])), "payload_too_large"),
            ("request_review", reviewArgs(meta: .object(["title": .string(String(repeating: "é", count: 81))])), "payload_too_large"),
            ("request_review", reviewArgs(meta: .object(["message": .string(secretMarker + String(repeating: "m", count: 1000))])), "payload_too_large"),
            ("request_review", reviewArgs(meta: .object(["agent": .string(String(repeating: "a", count: 81))])), "payload_too_large"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["provider": .string(String(repeating: "p", count: 65))])])), "payload_too_large"),
            ("request_review", reviewArgs(meta: .object(["session": .object(["id": .string(String(repeating: "i", count: 257))])])), "payload_too_large")
        ]

        for (toolName, args, expectedCode) in invalidCalls {
            let result = try await client.callTool(name: toolName, arguments: args)
            XCTAssertTrue(result.isError, "Expected isError: true for '\(toolName)' with args \(args)")
            XCTAssertNil(result.structuredContent)
            let payload = try decodeToolPayloadText(result)
            let errorBody = try XCTUnwrap(payload["error"]?.objectValue)
            XCTAssertEqual(
                errorBody["code"]?.stringValue,
                expectedCode,
                "Expected '\(expectedCode)' for '\(toolName)' with args \(args)"
            )
            let message = try XCTUnwrap(errorBody["message"]?.stringValue)
            XCTAssertFalse(
                message.contains(secretMarker),
                "Validation error must never echo sensitive supplied values."
            )
        }

        // Each session is otherwise complete, so the message must name the field that was rejected.
        let sessionErrors: [([String: MCP.Value], String)] = [
            (["provider": .int(9), "id": .string("safe")], "Argument 'meta.session.provider' must be a string."),
            (["provider": .string("codex"), "id": .bool(false)], "Argument 'meta.session.id' must be a string."),
            (["provider": .string("a\0b"), "id": .string("safe")], "Argument 'meta.session.provider' must not contain NUL bytes."),
            (["provider": .string("codex"), "id": .string("a\0b")], "Argument 'meta.session.id' must not contain NUL bytes."),
            (["provider": .string("codex"), "id": .string("safe"), "token": .string(secretMarker)], "Unknown argument: 'meta.session.token'.")
        ]
        for (session, expectedMessage) in sessionErrors {
            let result = try await client.callTool(name: "request_review", arguments: reviewArgs(meta: .object(["session": .object(session)])))
            XCTAssertTrue(result.isError)
            XCTAssertEqual(try decodeToolPayloadText(result)["error"]?.objectValue?["message"]?.stringValue, expectedMessage)
        }

        // Only the valid boundary request may reach the handler.
        XCTAssertEqual(fake.recordedCalls.requestReview.count, 1)
        XCTAssertTrue(fake.recordedCalls.createDocument.isEmpty)
        XCTAssertTrue(fake.recordedCalls.updateSection.isEmpty)
        XCTAssertTrue(fake.recordedCalls.replaceReport.isEmpty)
    }

    // MARK: - Live Shared Feedback Integration (get_comments & reply_to_comment)

    func testLiveFeedbackToolsEnforceAccessPrivacyRevisionChecksAndOnFeedbackChangeWithoutInboxEvents() async throws {
        let tempDir = try makeTempDirectory(prefix: "neonink-mcp-live-feedback")
        let sharedDir = tempDir.appendingPathComponent("SharedProject", isDirectory: true)
        let privateDir = tempDir.appendingPathComponent("PrivateDiary", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let planText = "# Migration Plan\n\nSwitch traffic over in one step.\n"
        let planData = Data(planText.utf8)
        let planRevision = DocumentRevisionHasher.sha256Hex(data: planData)
        try writeBytes(planData, to: "plans/migration.md", in: sharedDir)
        try writeUTF8("# Private Diary\n\nTop secret entry.\n", to: "diary.md", in: privateDir)

        let stateURL = tempDir.appendingPathComponent("AppState/state.json", isDirectory: false)
        let sharedLibrary = LibraryRecord(
            displayName: "Shared Project",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: sharedDir).path
        )
        let privateLibrary = LibraryRecord(
            displayName: "Private Diary",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: privateDir).path
        )
        try PersistenceStore(fileURL: stateURL).save(
            AppStateSnapshot(libraries: [sharedLibrary, privateLibrary])
        )

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readOnly, for: sharedLibrary.id)

        let reviewQueue = MCPReviewQueue(stateURL: stateURL)
        let commentStore = SharedCommentStore(stateURL: stateURL)
        let privateNoteStore = PrivateNoteStore(stateURL: stateURL)

        let planDocID = DocumentID(libraryID: sharedLibrary.id, relativePath: "plans/migration.md")
        let sharedAnchor = TextQuoteAnchor(
            quote: "Switch traffic over in one step.",
            prefix: "PRIVATE_PREFIX_CONTEXT_NEVER_EXPOSE ",
            suffix: " PRIVATE_SUFFIX_CONTEXT_NEVER_EXPOSE",
            anchoredRevision: planRevision,
            surface: .renderedMarkdown,
            utf16Range: NSRange(location: 18, length: 32)
        )
        let sharedThread = try await commentStore.startThread(
            documentID: planDocID,
            anchor: sharedAnchor,
            body: "How do we roll back if the migration fails?"
        )
        _ = try await privateNoteStore.createNote(
            documentID: planDocID,
            anchor: sharedAnchor,
            body: "SYNTHETIC_PRIVATE_NOTE_MUST_NEVER_APPEAR"
        )

        let notifiedDocuments = Mutex<[DocumentID]>([])
        let handler = MCPLiveToolHandler(
            accessStore: accessStore,
            reviewQueue: reviewQueue,
            commentStore: commentStore,
            onFeedbackChange: { documentID in
                notifiedDocuments.withLock { $0.append(documentID) }
            }
        )
        let (server, client) = try await connectClient(handler: handler)
        defer { Task { await client.disconnect(); await server.stop() } }

        // 1. Private unshared library fails closed for get_comments.
        let privateGet = try await client.callTool(name: "get_comments", arguments: [
            "library_id": .string(privateLibrary.id.uuidString),
            "path": .string("diary.md")
        ])
        XCTAssertTrue(privateGet.isError)
        XCTAssertNil(privateGet.structuredContent)
        let privateGetPayload = try decodeToolPayloadText(privateGet)
        XCTAssertEqual(privateGetPayload["error"]?.objectValue?["code"]?.stringValue, "access_denied")
        let privateGetMessage = try XCTUnwrap(privateGetPayload["error"]?.objectValue?["message"]?.stringValue)
        XCTAssertFalse(privateGetMessage.contains("PrivateDiary"))

        // 2. Read-only shared library allows get_comments and strips private notes & implicit anchor context.
        let readOnlyGet = try await client.callTool(name: "get_comments", arguments: [
            "library_id": .string(sharedLibrary.id.uuidString),
            "path": .string("plans/migration.md")
        ])
        let readOnlyPayload = try assertSuccessPayloadMatchesStructured(readOnlyGet)
        guard case .text(let rawJSON, _, _) = try XCTUnwrap(readOnlyGet.content.first) else {
            return XCTFail("Expected text content")
        }
        XCTAssertFalse(rawJSON.contains("SYNTHETIC_PRIVATE_NOTE_MUST_NEVER_APPEAR"))
        XCTAssertFalse(rawJSON.contains("PRIVATE_PREFIX_CONTEXT_NEVER_EXPOSE"))
        XCTAssertFalse(rawJSON.contains("PRIVATE_SUFFIX_CONTEXT_NEVER_EXPOSE"))
        XCTAssertFalse(rawJSON.contains(sharedDir.path))
        XCTAssertEqual(readOnlyPayload["revision"]?.stringValue, planRevision)
        let returnedThreads = try XCTUnwrap(readOnlyPayload["threads"]?.arrayValue)
        XCTAssertEqual(returnedThreads.count, 1)
        XCTAssertEqual(
            returnedThreads[0].objectValue?["thread_id"]?.stringValue,
            sharedThread.id.uuidString.lowercased()
        )
        XCTAssertEqual(
            Set(try XCTUnwrap(returnedThreads[0].objectValue?["anchor"]?.objectValue).keys),
            ["quote", "anchored_revision"]
        )

        // 3. Read-only library rejects reply_to_comment with write_access_required and fires no notification.
        let readOnlyReply = try await client.callTool(name: "reply_to_comment", arguments: [
            "library_id": .string(sharedLibrary.id.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(planRevision),
            "thread_id": .string(sharedThread.id.uuidString),
            "body": .string("Should fail on read-only grant.")
        ])
        XCTAssertTrue(readOnlyReply.isError)
        XCTAssertNil(readOnlyReply.structuredContent)
        XCTAssertEqual(
            try decodeToolPayloadText(readOnlyReply)["error"]?.objectValue?["code"]?.stringValue,
            "write_access_required"
        )
        XCTAssertTrue(notifiedDocuments.withLock { $0 }.isEmpty)

        // 4. Upgrade to read/write: stale expected_revision returns conflict with current_revision.
        try accessStore.setAccessLevel(.readWrite, for: sharedLibrary.id)
        let staleRevision = String(repeating: "0", count: 64)
        let staleReply = try await client.callTool(name: "reply_to_comment", arguments: [
            "library_id": .string(sharedLibrary.id.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(staleRevision),
            "thread_id": .string(sharedThread.id.uuidString),
            "body": .string("Stale revision reply.")
        ])
        XCTAssertTrue(staleReply.isError)
        let staleErr = try XCTUnwrap(try decodeToolPayloadText(staleReply)["error"]?.objectValue)
        XCTAssertEqual(staleErr["code"]?.stringValue, "conflict")
        XCTAssertEqual(staleErr["current_revision"]?.stringValue, planRevision)
        XCTAssertTrue(notifiedDocuments.withLock { $0 }.isEmpty)

        // 5. Valid reply_to_comment persists .agent reply, notifies onFeedbackChange, and creates zero Inbox events.
        let committedReply = try await client.callTool(name: "reply_to_comment", arguments: [
            "library_id": .string(sharedLibrary.id.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(planRevision),
            "thread_id": .string(sharedThread.id.uuidString),
            "body": .string("Added staged rollback steps in section 3.")
        ])
        let committedPayload = try assertSuccessPayloadMatchesStructured(committedReply)
        XCTAssertEqual(committedPayload["reply"]?.objectValue?["author"]?.stringValue, "agent")
        XCTAssertEqual(
            committedPayload["reply"]?.objectValue?["body"]?.stringValue,
            "Added staged rollback steps in section 3."
        )
        XCTAssertEqual(committedPayload["thread"]?.objectValue?["is_resolved"]?.boolValue, false)
        XCTAssertEqual(notifiedDocuments.withLock { $0 }, [planDocID])
        XCTAssertTrue(try reviewQueue.pendingRequests().isEmpty)

        // 6. Default commentStore at stateURL reads the persisted reply without explicit commentStore injection.
        let defaultStoreHandler = MCPLiveToolHandler(stateURL: stateURL)
        let reloaded = try await defaultStoreHandler.getComments(
            MCPGetCommentsRequest(libraryID: sharedLibrary.id, path: "plans/migration.md")
        )
        XCTAssertEqual(reloaded.threads.count, 1)
        XCTAssertEqual(reloaded.threads[0].messages.count, 2)
        XCTAssertEqual(reloaded.threads[0].messages.last?.author, .agent)
        XCTAssertEqual(reloaded.threads[0].messages.last?.body, "Added staged rollback steps in section 3.")
    }
}
