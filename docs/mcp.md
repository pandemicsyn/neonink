# Local MCP server (`neonink-mcp`)

Neon Ink includes a standalone local Model Context Protocol (MCP) server over stdio so an AI agent can read and maintain Markdown documents and standalone HTML reports in libraries you explicitly share—without launching the Mac app.

## Share a library

1. In the Neon Ink sidebar, right-click a library and choose **Agent Access → Agent Access Settings…**.
2. Choose **Read Only** for research or **Read & Write** for edits and review requests. Check the folder and exclusions, then choose **Save Access**.
3. Point your MCP client at the executable using the [configuration below](#example-mcp-client-configuration). For a development build, use the absolute path to `.build/debug/neonink-mcp`.
4. Ask the agent to list shared libraries. Confirm that it sees only the folders you intended to share.

To revoke access, choose **Agent Access → Off**. These settings apply to clients using this server. They do not restrict other tools that can access files directly.

## Try a review with the app closed

Use a scratch library with a Markdown plan. Ask the agent to find a heading with `get_outline`, read the section, and preview a change with `update_section`. The replacement includes the heading. After you check the diff, have the agent repeat the call with `preview: false` and the same expected revision. If the file has changed, read it again and prepare a fresh preview.

Ask the agent to call `request_review` with the saved revision. Open Neon Ink and look in **Review Inbox**. The same workflow works for a standalone HTML report, using `replace_report` to update the whole file. Comments, private notes and revision approvals are planned for [Milestone 4](../ROADMAP.md).

## Security and library boundaries

- **Per-call authorization and live revocation.** Every tool call reloads persisted grants from `<stateDir>/MCP/access.json`, verifies the library's live on-disk directory identity, and re-authorizes immediately before returning sensitive results or committing writes. Revoking or downgrading a library's grant takes effect immediately without restarting `neonink-mcp`.
- **No grants by default.** Opening a folder in Neon Ink never shares it with MCP. Every library starts with MCP access off and requires an explicit `read_only` or `read_write` grant.
- **No leakage of private libraries.** Unshared libraries, local root paths, and filesystem metadata are never returned in tool results or error messages. Requests targeting an unshared or unknown `library_id` receive the same sanitized `access_denied` error.
- **Read/write required for mutations.** Creating documents, updating sections, replacing HTML reports, and submitting review requests all require a `read_write` grant.
- **Markdown and standalone HTML only.** Paths outside supported Markdown (`.md`, `.markdown`, `.mdown`, `.mkd`) and HTML (`.html`, `.htm`) extensions are rejected.
- **Preview by default on writes.** `create_document`, `update_section`, and `replace_report` default to `preview: true` and return a diff without touching disk. Agents must pass `preview: false` explicitly to commit.
- **Revision-checked edits and review requests.** `update_section`, `replace_report`, and `request_review` require `expected_revision` (the lowercase 64-character SHA-256 hex digest of the current file bytes). Stale writes return a `conflict` error with the fresh `current_revision` so the agent must reread before trying again.
- **No M4 comments or approvals yet.** Comment threads, private notes, and human revision approvals belong to Milestone 4 and are not exposed here.
- **App-independent execution.** `neonink-mcp` links only `NeonInkCore` and derives its state outside user libraries from the app's `state.json` location (`~/Library/Application Support/NeonInk/state.json` by default). Running it never launches `Neon Ink.app`.

## Running `neonink-mcp`

In packaged macOS releases, `neonink-mcp` is bundled and signed inside the app:

```text
/Applications/Neon Ink.app/Contents/MacOS/neonink-mcp
```

During local development:

```sh
swift build --product neonink-mcp
.build/debug/neonink-mcp --version
```

### Command-line options

| Option | Purpose |
| --- | --- |
| `--state-url <path>` | Override the `state.json` path used to derive MCP grant and review storage outside user libraries. |
| `-v`, `--version` | Print the server name and version and exit. |
| `-h`, `--help` | Print usage information and exit. |

### Example MCP client configuration

```json
{
  "mcpServers": {
    "neonink": {
      "command": "/Applications/Neon Ink.app/Contents/MacOS/neonink-mcp"
    }
  }
}
```

## Transport, framing, and input bounds

- **Protocol:** JSON-RPC 2.0 over newline-delimited stdio (`\n` framed; `\r\n` tolerated on input). Supported MCP protocol revisions: `2025-11-25`, `2025-06-18`, `2025-03-26`, `2024-11-05`. Versioned response fields are gated to the negotiated revision (`tools[].annotations` for `2025-03-26+`; `serverInfo.title` and `structuredContent` for `2025-06-18+`; omitted on `2024-11-05`).
- **Stdout protection:** At startup, `neonink-mcp` duplicates `stdout` onto a private descriptor reserved solely for JSON-RPC frames and redirects `STDOUT_FILENO` to `STDERR_FILENO`. All diagnostic logs go to `stderr`, preventing accidental log output from corrupting the protocol stream.
- **Lifecycle:** Clients must complete `initialize` before calling `tools/list` or `tools/call` (pre-initialization tool requests return JSON-RPC `-32002`). `ping` is accepted at any time. Notifications (`notifications/initialized`, `notifications/cancelled`) produce no response.
- **Optional `null` handling:** Optional protocol fields (`params` on requests/notifications without required params, `tools/list` `cursor`, `tools/call` `arguments`, `_meta`) and optional tool arguments treat explicit JSON `null` as omitted. On write tools, `preview: null` falls back to the safe `preview: true` default and never commits. Required fields and JSON-RPC request `id` still reject `null`.
- **Input bounds:** Messages are read incrementally with a hard per-message byte cap (4 MiB by default; oversized lines are discarded without unbounded buffering). JSON nesting depth (32), pagination limits, and UTF-8 byte caps—content (2 MiB / 2,097,152 UTF-8 bytes), path and `path_prefix` (1024 UTF-8 bytes), query (512 UTF-8 bytes), and section ID (512 UTF-8 bytes)—are enforced before dispatch. Because JSON Schema `maxLength` counts Unicode code points rather than UTF-8 bytes, tool schemas state these UTF-8 byte caps in property descriptions instead of setting `maxLength` (except `expected_revision`, which is a fixed 64-character ASCII hex string).

## Tools

All wire names and fields use `snake_case`. `library_id` is a UUID string, `path` is a forward-slash relative path inside the library (no leading `/`, `~`, `\`, `.`, `..`, or control characters), and `revision` / `expected_revision` are lowercase 64-character SHA-256 hex digests of the actual file bytes.

### Read and discovery tools

| Tool | Required arguments | Optional arguments | Purpose |
| --- | --- | --- | --- |
| `list_libraries` | — | — | Lists explicitly shared libraries (`library_id`, `display_name`, `access_level`: `read_only` or `read_write`). |
| `list_documents` | `library_id` | `path_prefix`, `format`, `limit`, `offset` | Lists Markdown and HTML documents in one shared library. |
| `search` | `query` | `library_id`, `format`, `limit` | Searches across one shared library or all shared libraries. |
| `get_outline` | `library_id`, `path` | — | Returns headings, disambiguating occurrence counts, byte ranges, opaque revision-bound `section_id` values, and current `revision`. |
| `read_document` | `library_id`, `path` | `max_bytes` | Reads document text and returns its current `revision`, `byte_count`, and `truncated` flag. |
| `read_section` | `library_id`, `path`, `section_id` | `expected_revision` | Reads one Markdown section (heading through nested content up to the next same-or-higher heading). |
| `get_backlinks` | `library_id`, `path` | `limit` | Lists documents in the shared library that link to the target document. |

### Write and review tools (`read_write` grant required)

| Tool | Required arguments | Optional arguments | Format scope |
| --- | --- | --- | --- |
| `create_document` | `library_id`, `path`, `content` | `preview` (default `true`) | Markdown or HTML (create only; conflicts if file exists). |
| `update_section` | `library_id`, `path`, `expected_revision`, `section_id`, `content` | `preview` (default `true`) | Markdown only. Replaces the section including its heading line. |
| `replace_report` | `library_id`, `path`, `expected_revision`, `content` | `preview` (default `true`) | HTML only (`.html`, `.htm`). Replaces the complete file atomically. |
| `request_review` | `library_id`, `path`, `expected_revision` | — | Markdown or HTML. Verifies current bytes and enqueues a deduplicated pending review request (`created: true` or `false`). |

Tool annotations (`2025-03-26+`) set `destructiveHint: true` on `update_section` and `replace_report` because committing with `preview: false` overwrites existing file content, and `destructiveHint: false` on additive `create_document`, `request_review`, and all read-only tools.

Write tools return:

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "plans/migration.md",
  "format": "markdown",
  "applied": false,
  "preview": true,
  "previous_revision": "aaaa...aaaa",
  "resulting_revision": "bbbb...bbbb",
  "diff": "--- plans/migration.md\n+++ plans/migration.md\n...",
  "byte_count": 1024
}
```

## Errors

- **Protocol and RPC errors** return standard JSON-RPC 2.0 error responses (`-32700` Parse error, `-32600` Invalid Request, `-32601` Method not found, `-32602` Invalid params for malformed RPC envelopes/params, unsupported cursors, unknown tool names, or non-object `arguments`, `-32002` Server not initialized).
- **Tool input validation and execution errors** for known tools return an MCP `CallToolResult` with `"isError": true` and a structured JSON payload so agents can inspect the error code and self-correct:

```json
{
  "error": {
    "code": "conflict",
    "message": "Document revision does not match expected_revision.",
    "current_revision": "cccc...cccc"
  }
}
```

Defined error codes: `invalid_arguments`, `access_denied`, `write_access_required`, `not_found`, `conflict`, `unsupported_format`, `invalid_path`, `payload_too_large`, `service_unavailable`, and `internal_error`. Unexpected internal exceptions are logged only to `stderr` and returned as a sanitized `internal_error`.

See the [architecture](architecture.md) for how reads, atomic writes, and durable review requests fit alongside the Mac reader, and the [roadmap](../ROADMAP.md) for upcoming review features.
