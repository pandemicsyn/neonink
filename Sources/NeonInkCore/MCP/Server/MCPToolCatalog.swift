import Foundation
import MCP

/// Authoritative MCP tool discovery definitions and JSON Schemas for all supported Neon Ink tools.
public enum MCPToolCatalog {
    public static func tools(limits: MCPInputLimits = .default) -> [MCP.Tool] {
        [
            listLibrariesTool(),
            listDocumentsTool(limits: limits),
            searchTool(limits: limits),
            getOutlineTool(limits: limits),
            readDocumentTool(limits: limits),
            readSectionTool(limits: limits),
            getBacklinksTool(limits: limits),
            createDocumentTool(limits: limits),
            updateSectionTool(limits: limits),
            replaceReportTool(limits: limits),
            requestReviewTool(limits: limits)
        ]
    }

    private static func listLibrariesTool() -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.listLibraries.rawValue,
            description: "List libraries explicitly shared with MCP and their granted access level. Private libraries are never returned.",
            inputSchema: objectSchema(properties: [:], required: []),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func listDocumentsTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.listDocuments.rawValue,
            description: "List Markdown and HTML documents inside an explicitly shared library.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path_prefix": stringSchema(
                        "Optional relative folder prefix inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "format": formatSchema("Optional document format filter ('markdown' or 'html')."),
                    "limit": integerSchema(
                        "Maximum number of documents to return (default 100).",
                        minimum: 1,
                        maximum: limits.maxListLimit
                    ),
                    "offset": integerSchema(
                        "Zero-based pagination offset (default 0).",
                        minimum: 0,
                        maximum: limits.maxListOffset
                    )
                ],
                required: ["library_id"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func searchTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.search.rawValue,
            description: "Search titles, headings, and text across one shared library or all shared libraries.",
            inputSchema: objectSchema(
                properties: [
                    "query": stringSchema(
                        "Search query string.",
                        minLength: 1,
                        maxBytes: limits.maxQueryBytes
                    ),
                    "library_id": uuidSchema("Optional shared library identifier to scope search."),
                    "format": formatSchema("Optional document format filter ('markdown' or 'html')."),
                    "limit": integerSchema(
                        "Maximum number of matches to return (default 20).",
                        minimum: 1,
                        maximum: limits.maxSearchLimit
                    )
                ],
                required: ["query"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func getOutlineTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.getOutline.rawValue,
            description: "Return the heading outline, revision-bound opaque section identifiers, and current SHA-256 revision of a document.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to a Markdown or HTML document inside the library.",
                        maxBytes: limits.maxPathBytes
                    )
                ],
                required: ["library_id", "path"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func readDocumentTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.readDocument.rawValue,
            description: "Read a Markdown or HTML document from a shared library along with its current SHA-256 revision.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to a Markdown or HTML document inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "max_bytes": integerSchema(
                        "Optional UTF-8 byte cap for returned content.",
                        minimum: 1,
                        maximum: limits.maxContentBytes
                    )
                ],
                required: ["library_id", "path"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func readSectionTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.readSection.rawValue,
            description: "Read a single Markdown section (heading through nested content) identified by an opaque revision-bound section_id.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown document inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "section_id": stringSchema(
                        "Opaque revision-bound section identifier returned by get_outline.",
                        minLength: 1,
                        maxBytes: limits.maxSectionIDBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Optional lowercase 64-character SHA-256 revision to verify before reading."
                    )
                ],
                required: ["library_id", "path", "section_id"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func getBacklinksTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.getBacklinks.rawValue,
            description: "Find documents in the shared library that link to the specified document.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to the target Markdown or HTML document inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "limit": integerSchema(
                        "Maximum number of backlinks to return (default 50).",
                        minimum: 1,
                        maximum: limits.maxBacklinksLimit
                    )
                ],
                required: ["library_id", "path"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func createDocumentTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.createDocument.rawValue,
            description: "Create a new Markdown or HTML document in a read/write shared library. Defaults to preview: true; pass preview: false to commit atomically.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path for the new Markdown or HTML document.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "content": stringSchema(
                        "Full UTF-8 content for the new document.",
                        maxBytes: limits.maxContentBytes
                    ),
                    "preview": previewSchema()
                ],
                required: ["library_id", "path", "content"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        )
    }

    private static func updateSectionTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.updateSection.rawValue,
            description: "Replace one Markdown section (including its heading) using expected_revision and section_id. Defaults to preview: true; pass preview: false to commit atomically.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown document.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the current file bytes."
                    ),
                    "section_id": stringSchema(
                        "Opaque revision-bound section identifier from get_outline.",
                        minLength: 1,
                        maxBytes: limits.maxSectionIDBytes
                    ),
                    "content": stringSchema(
                        "Replacement Markdown for the section, including its heading line.",
                        maxBytes: limits.maxContentBytes
                    ),
                    "preview": previewSchema()
                ],
                required: ["library_id", "path", "expected_revision", "section_id", "content"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: false
            )
        )
    }

    private static func replaceReportTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.replaceReport.rawValue,
            description: "Atomically replace a complete standalone HTML report using expected_revision. Defaults to preview: true; pass preview: false to commit.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the HTML report (.html or .htm).",
                        maxBytes: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the current report bytes."
                    ),
                    "content": stringSchema(
                        "Complete replacement HTML document content.",
                        maxBytes: limits.maxContentBytes
                    ),
                    "preview": previewSchema()
                ],
                required: ["library_id", "path", "expected_revision", "content"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: false
            )
        )
    }

    private static func requestReviewTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.requestReview.rawValue,
            description: "Submit a Markdown document or standalone HTML report in a read/write shared library to Neon Ink's durable review inbox after verifying expected_revision.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown or HTML document inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the bytes being submitted for review."
                    )
                ],
                required: ["library_id", "path", "expected_revision"]
            ),
            annotations: MCP.Tool.Annotations(
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    // MARK: - JSON Schema Builders

    private static func objectSchema(
        properties: [String: MCP.Value],
        required: [String]
    ) -> MCP.Value {
        var schema: [String: MCP.Value] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false)
        ]
        if !required.isEmpty {
            schema["required"] = .array(required.map { .string($0) })
        }
        return .object(schema)
    }

    private static func uuidSchema(_ description: String) -> MCP.Value {
        .object([
            "type": .string("string"),
            "format": .string("uuid"),
            "description": .string(description)
        ])
    }

    private static func relativePathSchema(_ description: String, maxBytes: Int) -> MCP.Value {
        .object([
            "type": .string("string"),
            "minLength": .int(1),
            "description": .string(describeUTF8ByteLimit(description, maxBytes: maxBytes))
        ])
    }

    private static func revisionSchema(_ description: String) -> MCP.Value {
        .object([
            "type": .string("string"),
            "pattern": .string("^[0-9a-f]{64}$"),
            "minLength": .int(64),
            "maxLength": .int(64),
            "description": .string(description)
        ])
    }

    private static func formatSchema(_ description: String) -> MCP.Value {
        .object([
            "type": .string("string"),
            "enum": .array([.string("markdown"), .string("html")]),
            "description": .string(description)
        ])
    }

    private static func stringSchema(
        _ description: String,
        minLength: Int? = nil,
        maxBytes: Int? = nil
    ) -> MCP.Value {
        var schema: [String: MCP.Value] = [
            "type": .string("string"),
            "description": .string(
                maxBytes.map { describeUTF8ByteLimit(description, maxBytes: $0) } ?? description
            )
        ]
        if let minLength {
            schema["minLength"] = .int(minLength)
        }
        return .object(schema)
    }

    private static func describeUTF8ByteLimit(_ description: String, maxBytes: Int) -> String {
        "\(description) Maximum \(maxBytes) UTF-8 bytes."
    }

    private static func integerSchema(
        _ description: String,
        minimum: Int,
        maximum: Int
    ) -> MCP.Value {
        .object([
            "type": .string("integer"),
            "minimum": .int(minimum),
            "maximum": .int(maximum),
            "description": .string(description)
        ])
    }

    private static func previewSchema() -> MCP.Value {
        .object([
            "type": .string("boolean"),
            "default": .bool(true),
            "description": .string(
                "When true (default), return a diff preview without modifying disk. Pass false explicitly to commit."
            )
        ])
    }
}
