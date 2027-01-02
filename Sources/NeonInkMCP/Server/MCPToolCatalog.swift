import MCP
import NeonInkCore

/// Authoritative MCP tool discovery definitions and JSON Schemas for all supported Neon Ink tools.
public enum MCPToolCatalog {
    private static let readOnly = MCP.Tool.Annotations(
        readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false
    )
    private static let additiveWrite = MCP.Tool.Annotations(
        readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false
    )
    private static let destructiveWrite = MCP.Tool.Annotations(
        readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false
    )

    public static func tools(limits: MCPInputLimits = .default) -> [MCP.Tool] {
        [
            MCP.Tool(
                name: MCPToolName.getMarkdownGuide.rawValue,
                description: "Get this app’s Markdown authoring guide before writing notes. Includes examples for links, tags, tables, Mermaid, images and inline MP4 playback in Read and Live. Returns markdown without reading any library.",
                inputSchema: objectSchema(properties: [:], required: []),
                annotations: readOnly
            ),
            listLibrariesTool(),
            listDocumentsTool(limits: limits),
            listTagsTool(limits: limits),
            searchTool(limits: limits),
            documentInfoTool(
                .getMetadata,
                description: "Check availability without downloading a file. For local documents get the title, revision, size, modification date, tags and aliases. Markdown notes include a link to open in Neon Ink.",
                limits: limits
            ),
            documentInfoTool(
                .getOutline,
                description: "Return the heading outline, revision-bound opaque section identifiers, and current SHA-256 revision of a document.",
                limits: limits
            ),
            readDocumentTool(limits: limits),
            readSectionTool(limits: limits),
            getBacklinksTool(limits: limits),
            createDocumentTool(limits: limits),
            moveDocumentTool(limits: limits),
            updateSectionTool(limits: limits),
            replaceReportTool(limits: limits),
            requestReviewTool(limits: limits),
            getCommentsTool(limits: limits),
            replyToCommentTool(limits: limits)
        ]
    }

    private static func listLibrariesTool() -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.listLibraries.rawValue,
            description: "List libraries explicitly shared with MCP and their granted access level. Private libraries are never returned.",
            inputSchema: objectSchema(properties: [:], required: []),
            annotations: readOnly
        )
    }

    private static func listDocumentsTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.listDocuments.rawValue,
            description: "List Markdown and HTML documents and their availability (local, cloud_only or downloading). Only local files have revisions. If incomplete is true, some entries were unavailable. Listing never downloads files.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path_prefix": stringSchema(
                        "Optional relative folder prefix inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "format": formatSchema("Optional document format filter ('markdown' or 'html')."),
                    "limit": integerSchema(
                        "Maximum number of documents to return (default \(limits.defaultListLimit)).",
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
            annotations: readOnly
        )
    }

    private static func listTagsTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.listTags.rawValue,
            description: "List nested tags and document counts in local Markdown across shared libraries. Each file counts once per branch. Unavailable files make counts incomplete.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Optional shared library identifier."),
                    "prefix": stringSchema("Case-insensitive tag path prefix, such as travel/.", minLength: 1, maxBytes: limits.maxQueryBytes),
                    "limit": integerSchema("Maximum tags per page (default \(limits.defaultListLimit)).", minimum: 1, maximum: limits.maxListLimit),
                    "offset": integerSchema("Zero-based pagination offset (default 0).", minimum: 0, maximum: limits.maxListOffset)
                ],
                required: []
            ),
            annotations: readOnly
        )
    }

    private static func searchTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.search.rawValue,
            description: "Search titles, headings, aliases and text in local documents across shared libraries. Filter by tags, folder and format. Use has:task for unfinished tasks, has:attachment for local files and modified:7d for the last seven days. No iCloud downloads.",
            inputSchema: objectSchema(
                properties: [
                    "query": stringSchema(
                        "Combine text with tag:travel, -tag:archived or is:untagged. Parent tags include descendants. Quote operators to search literally.",
                        minLength: 1,
                        maxBytes: limits.maxQueryBytes
                    ),
                    "library_id": uuidSchema("Optional shared library identifier to scope search."),
                    "path_prefix": stringSchema("Optional relative folder prefix.", maxBytes: limits.maxPathBytes),
                    "format": formatSchema("Optional document format filter ('markdown' or 'html')."),
                    "limit": integerSchema(
                        "Maximum number of matches to return (default \(limits.defaultSearchLimit)).",
                        minimum: 1,
                        maximum: limits.maxSearchLimit
                    )
                ],
                required: ["query"]
            ),
            annotations: readOnly
        )
    }

    private static func documentInfoTool(_ name: MCPToolName, description: String, limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: name.rawValue,
            description: description,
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
            annotations: readOnly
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
            annotations: readOnly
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
                    )
                ],
                required: ["library_id", "path", "section_id"]
            ),
            annotations: readOnly
        )
    }

    private static func getBacklinksTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.getBacklinks.rawValue,
            description: "Find ordinary links, wiki links, aliases and note embeds pointing here in the same library. Each source includes its revision and up to 16 references. Ambiguous links are skipped. Unavailable sources make results incomplete.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to the target Markdown or HTML document inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "limit": integerSchema(
                        "Maximum number of backlinks to return (default \(limits.defaultBacklinksLimit)).",
                        minimum: 1,
                        maximum: limits.maxBacklinksLimit
                    )
                ],
                required: ["library_id", "path"]
            ),
            annotations: readOnly
        )
    }

    private static func createDocumentTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.createDocument.rawValue,
            description: "Create a new Markdown or HTML document in a read/write shared library. Defaults to preview: true. Pass preview: false to commit atomically. Saves stay out of Inbox by default. Check review_queued and use request_review only when a person’s attention is needed. Use optional meta for context. Include meta.session only if you know both the provider and ID. Omit if unknown and never invent identifiers.",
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
                    "preview": previewSchema(),
                    "meta": reviewMetadataSchema(limits: limits)
                ],
                required: ["library_id", "path", "content"]
            ),
            annotations: additiveWrite
        )
    }

    private static func moveDocumentTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.moveDocument.rawValue,
            description: "Move or rename one Markdown note in a read/write shared library. Keep its extension and choose an unused path in an existing folder. Preview first. Inspect link_changes and skipped_count. Commit with preview: false and the returned preview_id. Neon Ink applies the listed replacements. Check remaining_repairs after the move. Never repeat an applied move. Use optional meta for context. Include meta.session only when you know both the provider and ID. Omit if unknown and never invent identifiers.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of the shared library containing both paths."),
                    "path": relativePathSchema("Current relative path of the Markdown note.", maxBytes: limits.maxPathBytes),
                    "destination_path": relativePathSchema("New library-relative path including the filename.", maxBytes: limits.maxPathBytes),
                    "expected_revision": revisionSchema("Saved revision from get_metadata or read_document."),
                    "preview": booleanSchema("Preview the move and link changes without saving. Pass false to commit.", defaultValue: true),
                    "preview_id": revisionSchema("Required when committing. Copy from the matching preview."),
                    "allow_unrepaired_links": booleanSchema("Only pass true if the user accepts links that cannot be repaired or checked.", defaultValue: false),
                    "meta": reviewMetadataSchema(limits: limits)
                ],
                required: ["library_id", "path", "destination_path", "expected_revision"]
            ),
            annotations: destructiveWrite
        )
    }

    private static func updateSectionTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.updateSection.rawValue,
            description: "Replace one Markdown section (including its heading) using the revision-bound section_id. Defaults to preview: true. Pass preview: false to commit atomically. Saves stay out of Inbox by default. Check review_queued and use request_review only when a person’s attention is needed. Use optional meta for context. Include meta.session only if you know both the provider and ID. Omit if unknown and never invent identifiers.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown document.",
                        maxBytes: limits.maxPathBytes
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
                    "preview": previewSchema(),
                    "meta": reviewMetadataSchema(limits: limits)
                ],
                required: ["library_id", "path", "section_id", "content"]
            ),
            annotations: destructiveWrite
        )
    }

    private static func replaceReportTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.replaceReport.rawValue,
            description: "Replace a complete standalone HTML file atomically using expected_revision. Defaults to preview: true. Pass preview: false to commit. Saves stay out of Inbox by default. Check review_queued and use request_review only when a person’s attention is needed. Use optional meta for context. Include meta.session only if you know both the provider and ID. Omit if unknown and never invent identifiers.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the HTML file (.html or .htm).",
                        maxBytes: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the current file bytes."
                    ),
                    "content": stringSchema(
                        "Complete replacement HTML document content.",
                        maxBytes: limits.maxContentBytes
                    ),
                    "preview": previewSchema(),
                    "meta": reviewMetadataSchema(limits: limits)
                ],
                required: ["library_id", "path", "expected_revision", "content"]
            ),
            annotations: destructiveWrite
        )
    }

    private static func requestReviewTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.requestReview.rawValue,
            description: "Only when a person’s attention is needed, submit a Markdown document or standalone HTML file in a read/write shared library to Inbox after verifying expected_revision, or enrich an already-queued revision with optional meta. A duplicate returns created: false. The status field does not reveal the reviewer’s decision. Include meta.session only if you know both the provider and ID. Omit if unknown and never invent identifiers.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown or HTML document inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the bytes being submitted for review."
                    ),
                    "meta": reviewMetadataSchema(limits: limits)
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

    private static func getCommentsTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.getComments.rawValue,
            description: "Read explicitly shared comment threads anchored to a Markdown or HTML document in a shared library. Private notes, unsaved changes, implicit anchor context, and approval state are never returned.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of an explicitly shared library."),
                    "path": relativePathSchema(
                        "Relative path to a Markdown or HTML document inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "include_resolved": booleanSchema(
                        "When true (default), include resolved shared comment threads. Pass false to return only unresolved threads.",
                        defaultValue: true
                    ),
                    "limit": integerSchema(
                        "Maximum number of shared comment threads to return (default \(limits.defaultCommentsPageLimit)).",
                        minimum: 1,
                        maximum: limits.maxCommentsLimit
                    ),
                    "offset": integerSchema(
                        "Zero-based pagination offset (default 0).",
                        minimum: 0,
                        maximum: limits.maxListOffset
                    ),
                    "max_messages_per_thread": integerSchema(
                        "Optional maximum number of recent messages to return per thread (default \(limits.defaultMessagesPerThreadLimit)).",
                        minimum: 1,
                        maximum: limits.maxMessagesPerThread
                    )
                ],
                required: ["library_id", "path"]
            ),
            annotations: readOnly
        )
    }

    private static func replyToCommentTool(limits: MCPInputLimits) -> MCP.Tool {
        MCP.Tool(
            name: MCPToolName.replyToComment.rawValue,
            description: "Append an agent reply to an existing explicitly shared comment thread in a read/write shared library after verifying expected_revision. Cannot create threads, resolve comments, approve revisions, or access private notes.",
            inputSchema: objectSchema(
                properties: [
                    "library_id": uuidSchema("Identifier of a read/write shared library."),
                    "path": relativePathSchema(
                        "Relative path to the Markdown or HTML document inside the library.",
                        maxBytes: limits.maxPathBytes
                    ),
                    "expected_revision": revisionSchema(
                        "Required lowercase 64-character SHA-256 revision of the current document bytes."
                    ),
                    "thread_id": uuidSchema(
                        "Identifier of an existing explicitly shared comment thread on the document."
                    ),
                    "body": stringSchema(
                        "Reply message text authored by the agent.",
                        minLength: 1,
                        maxBytes: limits.maxReplyBodyBytes
                    )
                ],
                required: ["library_id", "path", "expected_revision", "thread_id", "body"]
            ),
            annotations: additiveWrite
        )
    }

    // MARK: - JSON Schema Builders

    private static func objectSchema(
        properties: [String: MCP.Value],
        required: [String],
        description: String? = nil
    ) -> MCP.Value {
        var schema: [String: MCP.Value] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false)
        ]
        if let description {
            schema["description"] = .string(description)
        }
        if !required.isEmpty {
            schema["required"] = .array(required.map { .string($0) })
        }
        return .object(schema)
    }

    private static func reviewMetadataSchema(limits: MCPInputLimits) -> MCP.Value {
        let spelling = "Start with an ASCII letter or digit. Use only ASCII letters, digits, hyphens, periods and underscores."
        let sessionSchema = objectSchema(
            properties: [
                "provider": stringSchema(
                    "Session provider identifier (for example, 'codex' or 'claude-code'). \(spelling)",
                    maxBytes: limits.maxMetaSessionProviderBytes
                ),
                "id": stringSchema(
                    "Original session or thread ID from your runtime. \(spelling)",
                    maxBytes: limits.maxMetaSessionIDBytes
                )
            ],
            required: ["provider", "id"],
            description: "Include the original session only when you know both the provider and ID. Omit if unknown and never invent identifiers."
        )

        return objectSchema(
            properties: [
                "title": stringSchema(
                    "Optional short title summarizing the change or review request.",
                    maxBytes: limits.maxMetaTitleBytes
                ),
                "message": stringSchema(
                    "Optional reviewer note explaining what changed or what needs attention.",
                    maxBytes: limits.maxMetaMessageBytes
                ),
                "agent": stringSchema(
                    "Optional agent name submitting the change or review request.",
                    maxBytes: limits.maxMetaAgentBytes
                ),
                "session": sessionSchema
            ],
            required: [],
            description: "Optional review submission metadata attached when a write commits or when requesting review. Omit meta.session if either the provider or ID is unknown."
        )
    }

    private static func uuidSchema(_ description: String) -> MCP.Value {
        .object([
            "type": .string("string"),
            "format": .string("uuid"),
            "description": .string(description)
        ])
    }

    private static func relativePathSchema(_ description: String, maxBytes: Int) -> MCP.Value {
        stringSchema(description, minLength: 1, maxBytes: maxBytes)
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

    private static func booleanSchema(
        _ description: String,
        defaultValue: Bool
    ) -> MCP.Value {
        .object([
            "type": .string("boolean"),
            "default": .bool(defaultValue),
            "description": .string(description)
        ])
    }

    private static func previewSchema() -> MCP.Value {
        booleanSchema(
            "When true (default), return a diff preview without modifying disk. Pass false explicitly to commit.",
            defaultValue: true
        )
    }
}
