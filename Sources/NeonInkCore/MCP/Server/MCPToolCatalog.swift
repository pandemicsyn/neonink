import Foundation

/// Authoritative MCP tool discovery definitions and JSON Schemas for all supported M3 tools.
public enum MCPToolCatalog {
    public static func definitions(limits: MCPInputLimits = .default) -> [MCPToolDefinition] {
        [
            listLibrariesDefinition(),
            listDocumentsDefinition(limits: limits),
            searchDefinition(limits: limits),
            getOutlineDefinition(limits: limits),
            readDocumentDefinition(limits: limits),
            readSectionDefinition(limits: limits),
            getBacklinksDefinition(limits: limits),
            createDocumentDefinition(limits: limits),
            updateSectionDefinition(limits: limits),
            replaceReportDefinition(limits: limits),
            requestReviewDefinition(limits: limits)
        ]
    }

    private static func listLibrariesDefinition() -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.listLibraries.rawValue,
            description: "List libraries explicitly shared with MCP and their granted access level. Private libraries are never returned.",
            inputSchema: objectSchema(properties: [:], required: []),
            annotations: MCPToolAnnotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func listDocumentsDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.listDocuments.rawValue,
            description: "List Markdown and HTML documents inside an explicitly shared library.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path_prefix": stringSchema(
                        "Optional relative folder prefix inside the library.",
                        maxLength: limits.maxPathBytes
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
            annotations: MCPToolAnnotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func searchDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.search.rawValue,
            description: "Search titles, headings, and text across one shared library or all shared libraries.",
            inputSchema: objectSchema(
                properties: [
                    "query": stringSchema(
                        "Search query string.",
                        minLength: 1,
                        maxLength: limits.maxQueryBytes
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
            annotations: MCPToolAnnotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func getOutlineDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.getOutline.rawValue,
            description: "Return the heading outline, revision-bound opaque section identifiers, and current SHA-256 revision of a document.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to a Markdown or HTML document inside the library.",
                        maxLength: limits.maxPathBytes
                    )
                ],
                required: ["library_id", "path"]
            ),
            annotations: MCPToolAnnotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func readDocumentDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.readDocument.rawValue,
            description: "Read a Markdown or HTML document from a shared library along with its current SHA-256 revision.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to a Markdown or HTML document inside the library.",
                        maxLength: limits.maxPathBytes
                    ),
                    "max_bytes": integerSchema(
                        "Optional UTF-8 byte cap for returned content.",
                        minimum: 1,
                        maximum: limits.maxContentBytes
                    )
                ],
                required: ["library_id", "path"]
            ),
            annotations: MCPToolAnnotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func readSectionDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.readSection.rawValue,
            description: "Read a single Markdown section (heading through nested content) identified by an opaque revision-bound section_id.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown document inside the library.",
                        maxLength: limits.maxPathBytes
                    ),
                    "section_id": stringSchema(
                        "Opaque revision-bound section identifier returned by get_outline.",
                        minLength: 1,
                        maxLength: limits.maxSectionIDBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Optional lowercase 64-character SHA-256 revision to verify before reading."
                    )
                ],
                required: ["library_id", "path", "section_id"]
            ),
            annotations: MCPToolAnnotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func getBacklinksDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.getBacklinks.rawValue,
            description: "Find documents in the shared library that link to the specified document.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to the target Markdown or HTML document inside the library.",
                        maxLength: limits.maxPathBytes
                    ),
                    "limit": integerSchema(
                        "Maximum number of backlinks to return (default 50).",
                        minimum: 1,
                        maximum: limits.maxBacklinksLimit
                    )
                ],
                required: ["library_id", "path"]
            ),
            annotations: MCPToolAnnotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    private static func createDocumentDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.createDocument.rawValue,
            description: "Create a new Markdown or HTML document in a read/write shared library. Defaults to preview: true; pass preview: false to commit atomically.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path for the new Markdown or HTML document.",
                        maxLength: limits.maxPathBytes
                    ),
                    "content": stringSchema(
                        "Full UTF-8 content for the new document.",
                        maxLength: limits.maxContentBytes
                    ),
                    "preview": previewSchema()
                ],
                required: ["library_id", "path", "content"]
            ),
            annotations: MCPToolAnnotations(
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        )
    }

    private static func updateSectionDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.updateSection.rawValue,
            description: "Replace one Markdown section (including its heading) using expected_revision and section_id. Defaults to preview: true; pass preview: false to commit atomically.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown document.",
                        maxLength: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the current file bytes."
                    ),
                    "section_id": stringSchema(
                        "Opaque revision-bound section identifier from get_outline.",
                        minLength: 1,
                        maxLength: limits.maxSectionIDBytes
                    ),
                    "content": stringSchema(
                        "Replacement Markdown for the section, including its heading line.",
                        maxLength: limits.maxContentBytes
                    ),
                    "preview": previewSchema()
                ],
                required: ["library_id", "path", "expected_revision", "section_id", "content"]
            ),
            annotations: MCPToolAnnotations(
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        )
    }

    private static func replaceReportDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.replaceReport.rawValue,
            description: "Atomically replace a complete standalone HTML report using expected_revision. Defaults to preview: true; pass preview: false to commit.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the HTML report (.html or .htm).",
                        maxLength: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the current report bytes."
                    ),
                    "content": stringSchema(
                        "Complete replacement HTML document content.",
                        maxLength: limits.maxContentBytes
                    ),
                    "preview": previewSchema()
                ],
                required: ["library_id", "path", "expected_revision", "content"]
            ),
            annotations: MCPToolAnnotations(
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: false
            )
        )
    }

    private static func requestReviewDefinition(limits: MCPInputLimits) -> MCPToolDefinition {
        MCPToolDefinition(
            name: MCPToolName.requestReview.rawValue,
            description: "Submit a Markdown document or standalone HTML report in a read/write shared library to Neon Ink's durable review inbox after verifying expected_revision.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown or HTML document inside the library.",
                        maxLength: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the bytes being submitted for review."
                    )
                ],
                required: ["library_id", "path", "expected_revision"]
            ),
            annotations: MCPToolAnnotations(
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        )
    }

    // MARK: - JSON Schema Builders

    private static func objectSchema(
        properties: [String: MCPJSONValue],
        required: [String]
    ) -> MCPJSONValue {
        var schema: [String: MCPJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false)
        ]
        if !required.isEmpty {
            schema["required"] = .array(required.map { .string($0) })
        }
        return .object(schema)
    }

    private static func uuidSchema(_ description: String) -> MCPJSONValue {
        .object([
            "type": .string("string"),
            "format": .string("uuid"),
            "description": .string(description)
        ])
    }

    private static func relativePathSchema(_ description: String, maxLength: Int) -> MCPJSONValue {
        .object([
            "type": .string("string"),
            "minLength": .int(1),
            "maxLength": .int(Int64(maxLength)),
            "description": .string(description)
        ])
    }

    private static func revisionSchema(_ description: String) -> MCPJSONValue {
        .object([
            "type": .string("string"),
            "pattern": .string("^[0-9a-f]{64}$"),
            "minLength": .int(64),
            "maxLength": .int(64),
            "description": .string(description)
        ])
    }

    private static func formatSchema(_ description: String) -> MCPJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array([.string("markdown"), .string("html")]),
            "description": .string(description)
        ])
    }

    private static func stringSchema(
        _ description: String,
        minLength: Int? = nil,
        maxLength: Int? = nil
    ) -> MCPJSONValue {
        var schema: [String: MCPJSONValue] = [
            "type": .string("string"),
            "description": .string(description)
        ]
        if let minLength {
            schema["minLength"] = .int(Int64(minLength))
        }
        if let maxLength {
            schema["maxLength"] = .int(Int64(maxLength))
        }
        return .object(schema)
    }

    private static func integerSchema(
        _ description: String,
        minimum: Int,
        maximum: Int
    ) -> MCPJSONValue {
        .object([
            "type": .string("integer"),
            "minimum": .int(Int64(minimum)),
            "maximum": .int(Int64(maximum)),
            "description": .string(description)
        ])
    }

    private static func previewSchema() -> MCPJSONValue {
        .object([
            "type": .string("boolean"),
            "default": .bool(true),
            "description": .string(
                "When true (default), return a diff preview without modifying disk. Pass false explicitly to commit."
            )
        ])
    }
}
