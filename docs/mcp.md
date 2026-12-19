# Connect an agent to Neon Ink

You can close the reader window while an agent updates a plan or sends a report for review. Neon Ink stays in the menu bar while the MCP server is enabled. **Quit Neon Ink** closes the local endpoint and disconnects agents.

## Set up access

1. Open **Settings → Agents** in Neon Ink and turn on the MCP server. The default endpoint is `http://127.0.0.1:7483/mcp`. If the port is busy, choose an available port from 1024 to 65535 and copy the new URL.
2. Choose **Copy Token**. Supply the value to the process running your agent as `NEON_INK_MCP_TOKEN`. Treat the token as a password. Keep it out of documents, shell history and version control.
3. Copy the configuration from **Client Setup** or configure the endpoint with an `Authorization: Bearer <token>` header. Use a client that supports [MCP 2026-07-28 over Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http). This is the only protocol revision Neon Ink serves.
4. In the sidebar, right-click a library and choose **Agent Access**. Select **Read Only** for research or **Read & Write** for edits and review requests. Check your exclusions before granting access.
5. Ask your agent to list the shared libraries. Verify the result before giving it a writing task.

The server and every library start **Off**. Turning on the server alone shares nothing. All callers with the token have the same grants. These controls apply to operations through Neon Ink. Other tools with filesystem access can still read or edit files directly.

## Try a review

Use a scratch library with a Markdown plan. Ask your agent to find the rollout heading, read its section and preview a change. Review the diff before asking the agent to save it. A section replacement includes the heading. If the file changes in the meantime, read the new revision and prepare a fresh preview.

Ask the agent to call `request_review` with the saved revision. Open **Review Inbox** from the menu bar. The same workflow works for a standalone HTML report. Change it with `replace_report`, then request review of the new revision. The preview keeps scripts disabled. Comments, private notes and approval are planned for [Milestone 4](../ROADMAP.md).

## Control or stop access

- **Close the reader** to keep working in the background. **Pause MCP Server** stops the listener until you resume or relaunch. Turn the server off to keep it off across launches.
- **Turn off a library** to remove it from the shared catalog. Removing or reconnecting a library also clears its grant. A folder whose identity changes needs a new grant.
- **Rotate…** to replace the server credential. Update every authorized client. **Revoke…** deletes the credential and disables the server. The app stores the credential in the macOS Keychain. The copy action uses a local clipboard and clears the token after one minute if it is still there.
- **Launch at Login** is optional in the installed app. Check System Settings if macOS requires approval.
- **Activity** shows recent requests and active subscriptions in this app session. The result distinguishes a preview from a saved edit, a new review request from a duplicate, and a tool error from a successful HTTP exchange. Client names are self-reported. The log keeps up to 100 entries in memory and omits arguments, file contents and tokens.

## HTTP and notifications

Neon Ink serves one endpoint on IPv4 loopback. It checks the host, origin and bearer token. Each POST contains one JSON-RPC request with protocol metadata. It can return a JSON response or a request-scoped server-sent event stream. No session bootstrap or separate executable is needed.

To verify the endpoint directly, run the following in a shell where the token is already available. Adjust the port if you changed it.

```sh
printf 'Authorization: Bearer %s\n' "$NEON_INK_MCP_TOKEN" | \
  curl --fail-with-body --silent --show-error --noproxy '*' http://127.0.0.1:7483/mcp \
    --header @- \
    --header 'Content-Type: application/json' \
    --header 'Accept: application/json, text/event-stream' \
    --header 'MCP-Protocol-Version: 2026-07-28' \
    --header 'Mcp-Method: server/discover' \
    --data '{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

Use `Mcp-Method` to match the JSON-RPC method. For `tools/call`, set `Mcp-Name` to the tool name. For `resources/read`, use the resource URI. Keep the protocol version in the header and body identical.

The `neonink://libraries` resource lists the currently shared libraries. Subscribe by sending a `subscriptions/listen` POST with the following body and matching headers.

```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "method": "subscriptions/listen",
  "params": {
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    },
    "notifications": { "resourceSubscriptions": ["neonink://libraries"] }
  }
}
```

After `notifications/subscriptions/acknowledged`, keep the stream open. On `notifications/resources/updated`, read the catalog again. Closing the stream cancels that subscription. Reconnect and read the current catalog after a restart. This feed covers library sharing changes. Document comments and approval events are outside M3.

The HTTP request limit is 4 MiB. Tool input limits include 2 MiB of UTF-8 content, 1,024 bytes for a path or path prefix, and 512 bytes each for a query or section ID. Each write defaults to preview. A real edit must explicitly set `preview` to `false`.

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

Tool annotations set `destructiveHint: true` on `update_section` and `replace_report` because committing with `preview: false` overwrites existing file content, and `destructiveHint: false` on additive `create_document`, `request_review`, and all read-only tools.

A preview includes a diff and both revisions.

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

Check the endpoint and port if the connection fails. If authentication fails, check the bearer header and replace any stale token. The protocol version and request metadata must match the current specification.

A failed tool call includes `isError: true` and a structured error. A conflict includes the current revision so the agent can reread the file.

```json
{
  "error": {
    "code": "conflict",
    "message": "Document revision does not match expected_revision.",
    "current_revision": "cccc...cccc"
  }
}
```

Tool errors include `invalid_arguments`, `access_denied`, `write_access_required`, `not_found`, `conflict`, `unsupported_format`, `invalid_path`, `payload_too_large`, `service_unavailable`, and `internal_error`. Unexpected errors use a generic message.

See the [architecture](architecture.md) for how reads, atomic writes, and durable review requests fit alongside the Mac reader, and the [roadmap](../ROADMAP.md) for upcoming review features.
