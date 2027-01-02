# MCP server and errors

Use the [app setup guide](../mcp.md) to connect a client. For a custom integration, see the [tool arguments](tools.md), [shared comment protocol](comments.md) and [access settings](../agents/access.md).

## HTTP and notifications

In **Settings → Agents → Server Settings…**, you can check the URL and port. The default is `http://127.0.0.1:7483/mcp`. If the port is busy, choose another from 1024 to 65535. HTTP clients send `Authorization: Bearer <token>`.

Neon Ink serves one endpoint on IPv4 loopback. It checks the host, origin and bearer token. Each POST contains one JSON-RPC request with protocol metadata and returns either a JSON response or a request-scoped server-sent event stream. It needs no session bootstrap. Clients that start with the older `initialize` handshake can run `neonink mcp` over stdio. The command forwards the same tool calls to this endpoint. Live change notifications require HTTP. See [how connections work](../architecture.md#agent-connections) for the sign-in and transport details.

To verify the endpoint directly, run the following command in a shell where the token is already available. Adjust the port if you changed it.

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

Set `Mcp-Method` to match the JSON-RPC method. For `tools/call`, set `Mcp-Name` to the tool name. For `resources/read`, use the resource URI. Keep the protocol version in the header and body identical.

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

After `notifications/subscriptions/acknowledged`, keep the stream open. On `notifications/resources/updated`, read the catalog again. Closing the stream cancels that subscription. Reconnect and read the current catalog after a restart. This feed covers library sharing changes. Shared comment activity and revision approvals do not emit subscription events.

The HTTP request limit is 4 MiB. Tool input limits include 2 MiB of UTF-8 content, 16 KiB (16,384 bytes) for a comment reply body, 1,024 bytes for a path or path prefix and 512 bytes each for a query or section ID. Returned comment quotes cap at 4 KiB and returned comment message bodies cap at 32 KiB. Each file write defaults to preview, and committing a file edit requires setting `preview` to `false`.

## Errors

If an app can’t connect, first check that the server is running in **Settings → Agents**. Try [listing your shared libraries](../guides/agent-connection.md) before repeating an edit. If you’re seeing a prompt, see [Claude’s extension warning](../agents/claude-desktop.md#why-does-claude-show-a-warning) or [macOS Keychain access](../guides/agent-connection.md#if-macos-asks-for-your-password).

For a direct HTTP connection, check the port, authorization header and [protocol version](#http-and-notifications). If you’ve replaced the token, copy a fresh configuration into the client’s private settings.

A failed tool call sets `isError` to `true` and returns a structured error. A revision conflict includes the current revision so the agent can reread the file. When the file is unavailable or another write is in progress, a conflict can omit `current_revision`.

```json
{
  "error": {
    "code": "conflict",
    "message": "Document revision does not match expected_revision.",
    "current_revision": "cccc...cccc"
  }
}
```

Tool errors include `invalid_arguments`, `access_denied`, `write_access_required`, `not_found`, `conflict`, `unsupported_format`, `invalid_path`, `payload_too_large`, `service_unavailable` and `internal_error`. Unexpected errors use a generic message.

See the [architecture](../architecture.md) for how reads, atomic writes and durable review requests fit alongside the Mac reader, and the [roadmap](../../ROADMAP.md) for the broader project plan.
