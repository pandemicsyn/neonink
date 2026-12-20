# Connect an agent to Neon Ink

You can close the reader window while an agent updates a plan or sends a report for review. Neon Ink stays in the menu bar while the MCP server is enabled. **Quit Neon Ink** closes the local endpoint and disconnects agents. Check the [roadmap](../ROADMAP.md) for delivery and verification status.

## Set up access

1. Open **Settings → Agents** in Neon Ink and turn on the MCP server. The default endpoint is `http://127.0.0.1:7483/mcp`. If the port is busy, choose an available port from 1024 to 65535 and copy the new URL.
2. Choose **Copy Token**. Supply the value to the process running your agent as `NEON_INK_MCP_TOKEN`. Treat the token as a password and keep it out of documents, shell history and version control.
3. Copy the configuration from **Client Setup** or configure the endpoint with an `Authorization: Bearer <token>` header. Use a client that supports [MCP 2026-07-28 over Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http), which is the only protocol revision Neon Ink serves.
4. In the sidebar, right-click a library and choose **Exclusions…** to check which folders and patterns stay hidden from scanning and agents. Then right-click the library, choose **Agent Access** and select **Read Only** for research or **Read & Write** for edits and review requests.
5. Ask your agent to list the shared libraries and verify the result before giving it a writing task.

The server and every library start **Off**. Turning on the server alone shares nothing. All callers with the token have the same grants. These controls apply to operations through Neon Ink. Other tools with filesystem access can still read or edit files directly.

### Claude Desktop

Claude Desktop starts local servers as programs, so it reaches Neon Ink through the [`mcp-remote`](https://www.npmjs.com/package/mcp-remote) bridge. Install Node.js, then choose **Claude Desktop** in **Client Setup** and copy the snippet into `~/Library/Application Support/Claude/claude_desktop_config.json`. Replace the placeholder with the value from **Copy Token** and restart Claude Desktop.

The snippet pins `mcp-remote@0.19.0` and passes `--protocol auto`, which lets the bridge speak MCP 2026-07-28 to Neon Ink. Without that flag, the bridge sends an older handshake and never connects. Claude Desktop does not read your shell environment, so the token is stored in that config file. Keep the file private and use **Rotate…** if it is exposed. If Claude Desktop cannot find `npx`, replace `npx` with its full path from `which npx`.

The **Code** tab in Claude Desktop uses the **Claude Code** snippet instead and connects without a bridge.

## Try a review

Start with a scratch library containing a Markdown plan. Ask your agent to find the rollout heading, read its section and preview a change. Review the diff before asking the agent to save with `preview` set to `false`. A section replacement includes the heading. If the file changes in the meantime, read the new revision and prepare a fresh preview.

Committed writes saved through Neon Ink appear in your **Inbox** automatically. Previews, unchanged or failed writes and your own edits stay out of your **Inbox**. Use **Recently Changed** to browse edits from any source across your libraries by modification time.

If an agent writes a Markdown file or standalone HTML report directly to disk inside a `read_write` library, it can call `request_review` with the current `expected_revision` to submit that revision. Neon Ink keeps one pending entry per document in your **Inbox**. Calling `request_review` after saving can add optional `meta` details without creating a duplicate item. If you later edit a pending submission yourself, the entry stays in your **Inbox** labeled **Modified since submission**.

Open your **Inbox** (`⇧⌘I`) from the sidebar or menu bar. Standalone HTML reports saved with `create_document` or `replace_report` follow the same loop. Keep reports self-contained. The preview blocks network access. JavaScript runs by default when a person opens the report or its revision. Only the person using Neon Ink can change the setting or approve a revision.

1. **Annotate a passage.** Select text in `plans/migration.md` or an isolated report such as `reports/benchmark.html`, click **Annotate in Review** (`⌥⌘N`) or open the **Review** inspector (`⌥⌘R`), and choose **Private** (default, stays on your Mac) or **Shared** to ask for rollback steps or a latency breakdown. Shared comments expose only the shared quote and thread messages, never private notes or surrounding context.
2. **Let the agent reply.** The agent calls `get_comments` to read shared threads on the document and answers with `reply_to_comment` using the current `expected_revision`.
3. **Revise safely.** When edits are needed, the agent reads the current revision, updates the Markdown section with `update_section` or regenerates the HTML report with `replace_report`, and can reply against the new `resulting_revision` to note what changed. If you are editing that Markdown file in Neon Ink’s source editor (`⌥⌘E`) when an agent saves, your unsaved draft stays in local recovery storage and opens beside the disk file in **Side-by-Side Merge** and **Side-by-Side Diff** views so neither edit is lost.
4. **Compare, resolve and approve.** The saved revision returns to your **Inbox**. In **Review**, click **Compare** to diff the current document against the pinned baseline (or advance that baseline explicitly), inspect replies, resolve or reopen the thread and approve that exact revision in Neon Ink. Opening a document, marking it reviewed, resolving a thread and approving a revision are separate decisions. Approval is human-only and bound to the exact revision (content hash and generation), so any later edit clears only approval while resolved threads stay resolved.

## Control or stop access

- **Close the reader** to keep working in the background. **Pause MCP Server** stops the listener until you resume or relaunch. Turn the server off to keep it off across launches.
- **Turn off a library** to remove it from the shared catalog. Removing or reconnecting a library also clears its grant. A folder whose identity changes needs a new grant.
- **Rotate…** replaces the server credential and requires updating every authorized client. **Revoke…** deletes the credential and disables the server. Credentials live in the macOS Keychain, and copying uses a local clipboard that clears the token after one minute if it is still there.
- **Launch at Login** is optional in the installed app. Check System Settings if macOS requires approval.
- **Activity** shows recent requests and active subscriptions in this app session. Entries distinguish previews from saved edits, new review requests from duplicates and tool errors from successful HTTP exchanges. Client names are self-reported. The log keeps up to 100 entries in memory and omits arguments, file contents, comment bodies and tokens.

## What agents can access

When the MCP server is **Off**, **Paused** or Neon Ink is quit, the loopback listener stops and no MCP requests are accepted. While the server is running, every authorized client with the bearer token receives the same per-library grants below, and every request rechecks server lifetime, library registration, verified root folder identity, exclusions and symlink containment fail-closed.

### Per-library access matrix

| Surface | Off (default) | Read Only (`read_only`) | Read & Write (`read_write`) |
| --- | --- | --- | --- |
| Library catalog (`list_libraries`, `neonink://libraries`) | Hidden | Listed as `read_only` | Listed as `read_write` |
| Discovery & reads (`list_documents`, `search`, `get_outline`, `read_document`, `read_section`, `get_backlinks`) | Blocked (`access_denied`); omitted from all-library search | Allowed on non-excluded Markdown & HTML files in the verified root | Allowed on non-excluded Markdown & HTML files in the verified root |
| Shared comment reads (`get_comments`) | Blocked (`access_denied`) | Allowed on active (non-archived) explicitly shared threads only | Allowed on active (non-archived) explicitly shared threads only |
| Comment replies (`reply_to_comment`) | Blocked (`access_denied`) | Blocked (`write_access_required`) | Allowed on active shared threads with matching `expected_revision`; leaves files and **Inbox** unchanged |
| File writes (`create_document`, `update_section`, `replace_report`) | Blocked (`access_denied`) | Blocked (`write_access_required`), including `preview: true` | Allowed with revision checks and atomic replacement (`preview` defaults to `true`) |
| Review queue & **Inbox** (`MCP/ReviewQueue/`, `request_review`) | Blocked (`access_denied`) | Blocked (`write_access_required`) | Committed byte-changing writes auto-enqueue; `request_review` submits or adds `meta` for verified disk revisions. Previews, unchanged/failed writes, comment replies and human edits do not enqueue |
| Excluded, hidden, package & symlink paths | Blocked (`access_denied`) | Blocked (`invalid_path`) | Blocked (`invalid_path`) |
| Private local data & human-only decisions | Never exposed | Never exposed | Never exposed |

### Shared data versus private local data

- **Exposed over MCP (shared libraries only):** Library UUID, display name, access level, canonical relative paths, document titles, formats, byte sizes, modification timestamps, SHA-256 revisions, Markdown outlines and sections, Markdown/HTML text, intra-library backlinks and active explicitly shared comment threads (bounded quote, anchored revision, resolution flag, message IDs, author, bounded message bodies and timestamps).
- **Always private on your Mac (even with `read_write`):** Unshared (**Off**) libraries, excluded/hidden/package/symlink paths, host filesystem paths, device/inode or volume identities and bookmarks, private notes and unshared highlights (`Annotations/Private/notes.json`), archived shared threads until human restoration, anchor prefix/suffix context and UTF-16 ranges, thread resolution timestamps, local editor drafts (`Drafts/`), reading history (`state.json`), pinned review baselines and human approval records (`RevisionReview/`), **Inbox** read/reviewed state (`Review/`), the local search index (`search.sqlite`), the Mermaid cache (`Caches/Mermaid/`), the in-memory activity log and the Keychain bearer token.
- **Human-only actions (no MCP tool):** Starting, resolving or reopening threads, reattaching anchors, restoring archived threads, marking **Inbox** submissions reviewed, approving or revoking revisions, changing the HTML JavaScript setting and changing library grants or exclusions.

### Independent filesystem tools

Neon Ink’s MCP grants apply **only** to calls through Neon Ink’s local MCP endpoint. Setting a library to **Off** or **Read Only**, or pausing/stopping the MCP server, does not restrict agents or external tools that have direct macOS filesystem access to those folders. Direct disk writes bypass MCP grants and never enter your **Inbox** automatically (a `read_write` agent can call `request_review` with the current `expected_revision` to submit a direct write). When Neon Ink observes a direct disk change, it preserves any unsaved local Markdown draft side by side on conflict and clears prior exact-revision human approval.

## HTTP and notifications

Neon Ink serves one endpoint on IPv4 loopback. It checks the host, origin and bearer token. Each POST contains one JSON-RPC request with protocol metadata and returns either a JSON response or a request-scoped server-sent event stream. No session bootstrap or separate executable is needed.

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

## Tools

Neon Ink exposes 13 tools (8 read and discovery tools, plus 5 write and review tools requiring a `read_write` grant). There is no `resolve_comment` tool and no approval tool. Starting threads, resolving or reopening threads, reattaching anchors and approving revisions remain human-only in Neon Ink. See the [feature catalog](features.md) for future tool ideas outside the current set.

All wire names and fields use `snake_case`, and every tool schema rejects unknown fields and wrong types with `invalid_arguments`. `library_id` and `thread_id` are UUID strings, `path` is a forward-slash relative path inside the library (no leading `/`, `~`, `\`, `.`, `..` or control characters), and `revision` and `expected_revision` are lowercase 64-character SHA-256 hex digests of the actual file bytes.

### Read and discovery tools

| Tool | Required arguments | Optional arguments | Purpose |
| --- | --- | --- | --- |
| `list_libraries` | None | None | Lists explicitly shared libraries (`library_id`, `display_name` and `access_level` set to `read_only` or `read_write`). |
| `list_documents` | `library_id` | `path_prefix`, `format`, `limit`, `offset` | Lists Markdown and HTML documents in one shared library. |
| `search` | `query` | `library_id`, `format`, `limit` | Searches across one shared library or all shared libraries. |
| `get_outline` | `library_id`, `path` | None | Returns headings, disambiguating occurrence counts, byte ranges, opaque revision-bound `section_id` values and current `revision`. |
| `read_document` | `library_id`, `path` | `max_bytes` | Reads document text and returns its current `revision`, `byte_count` and `truncated` flag. |
| `read_section` | `library_id`, `path`, `section_id` | `expected_revision` | Reads one Markdown section (heading through nested content up to the next same-or-higher heading). |
| `get_backlinks` | `library_id`, `path` | `limit` | Lists documents in the shared library that link to the target document. |
| `get_comments` | `library_id`, `path` | `include_resolved` (default `true`), `limit` (default `50`), `offset` (default `0`), `max_messages_per_thread` (default `50`) | Lists explicitly shared comment threads anchored to a Markdown or HTML document with current `revision` and bounded messages. |

### Write and review tools (`read_write` grant required)

| Tool | Required arguments | Optional arguments | Format scope |
| --- | --- | --- | --- |
| `create_document` | `library_id`, `path`, `content` | `preview` (default `true`), `meta` | Markdown or HTML (create only, conflicts if file exists). Saving with `preview` set to `false` adds the document to your **Inbox** automatically. |
| `update_section` | `library_id`, `path`, `expected_revision`, `section_id`, `content` | `preview` (default `true`), `meta` | Markdown only. Replaces the section including its heading line. Saving a changed section adds the document to your **Inbox** automatically. |
| `replace_report` | `library_id`, `path`, `expected_revision`, `content` | `preview` (default `true`), `meta` | HTML only (`.html`, `.htm`). Replaces the complete file atomically. Saving a changed report adds the document to your **Inbox** automatically. |
| `request_review` | `library_id`, `path`, `expected_revision` | `meta` | Markdown or HTML. Verifies current bytes for direct disk writes or follow-up submissions, creating or updating the document’s single pending **Inbox** entry without duplicates (`created` set to `true` or `false`). |
| `reply_to_comment` | `library_id`, `path`, `expected_revision`, `thread_id`, `body` | None | Markdown or HTML. Appends an `agent` reply to an existing shared thread after verifying `expected_revision`. Leaves document bytes and **Inbox** unchanged. |

Write responses report Inbox delivery with optional `review_queued` and `review_warning` fields. Previews omit both fields. Committed saves that leave file bytes unchanged return `review_queued` set to `false` and omit `review_warning`. Committed creates and byte-changing saves that queue for your Inbox return `review_queued` set to `true` and omit `review_warning`. When a save succeeds on disk and automatic Inbox delivery fails, the write returns `applied` set to `true`, `review_queued` set to `false` and a `review_warning` message. In that case, or whenever a follow-up `request_review` call is needed, pass the returned `path` and `resulting_revision` as `expected_revision` without repeating the successful write.

Tool annotations set `destructiveHint` to `true` on `update_section` and `replace_report` because committing with `preview` set to `false` overwrites existing file content. Additive tools (`create_document`, `request_review` and `reply_to_comment`) and all read-only tools set `destructiveHint` to `false`.

### Submission metadata (`meta`)

`create_document`, `update_section`, `replace_report` and `request_review` accept an optional `meta` tool argument inside `params.arguments`. This is separate from the JSON-RPC protocol `params._meta` object.

| Field | Type | UTF-8 byte limit | Purpose |
| --- | --- | --- | --- |
| `meta.title` | string (optional) | 160 | Short summary shown on the Inbox submission. |
| `meta.message` | string (optional) | 1,000 | Note explaining what changed or what to review. |
| `meta.agent` | string (optional) | 80 | Self-reported agent name. |
| `meta.session` | object (optional) | None | Originating agent chat reference (all subfields optional). |
| `meta.session.provider` | string (optional) | 64 | Provider identifier (for example `codex` or `claude-code`). |
| `meta.session.id` | string (optional) | 256 | Originating chat identifier or UUID from the agent app or CLI. |
| `meta.session.url` | string (optional) | 512 | Canonical session link when applicable. |

Every field in `meta` is optional and self-reported. Supply `meta.session` only when you know the originating agent chat details. A `session.id` identifies that conversation in your agent app or CLI, independent of the stateless MCP HTTP transport. Leave out `session` or any unknown subfield whenever that information is unavailable, and keep transcripts and secrets out of `meta`.

Neon Ink stores `meta` in local app storage outside your library folders and treats every field as self-reported context. It never automatically launches external applications or executes shell commands from `meta`. If an agent already saved a document through Neon Ink, a follow-up `request_review` call for that revision can add `meta` fields to the existing pending entry without creating a duplicate item.

- **`codex`.** Supply a thread UUID in `session.id` or a canonical `codex://threads/<uuid>` link in `session.url` ([Codex app commands](https://developers.openai.com/codex/app/commands/)).
- **`claude-code`.** A UUID in `session.id` enables a copy-only `claude --resume <uuid>` command ([Claude Code CLI reference](https://code.claude.com/docs/en/cli-reference)).
- **Other providers.** Neon Ink offers copying `session.id` only.

`meta.session.id` accepts up to 256 UTF-8 bytes as a UUID or an ASCII identifier starting with a letter or digit and using only letters, digits, `-`, `.` and `_`. `meta.session.provider` uses the same ASCII identifier shape up to 64 UTF-8 bytes. `meta.session.url` accepts up to 512 UTF-8 bytes on the wire, and Neon Ink keeps only canonical `codex://threads/<uuid>` links. Unknown keys, wrong types, NUL bytes and values over the byte limits return `invalid_arguments` or `payload_too_large`. Unsupported `meta.session` values are dropped during normalization, and a mismatched `codex://threads/<uuid>` link or an invalid `session.url` for `codex` drops the `session` reference.

The following `request_review` arguments use synthetic IDs to show a Codex submission with a title, note and thread link.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "plans/migration.md",
  "expected_revision": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "meta": {
    "title": "Add rollback steps to migration plan",
    "message": "Added staged rollback steps and verification checks after the rollout section.",
    "agent": "Codex",
    "session": {
      "provider": "codex",
      "id": "22222222-2222-4222-8222-222222222222",
      "url": "codex://threads/22222222-2222-4222-8222-222222222222"
    }
  }
}
```

When only a Claude Code session UUID is known, omit the remaining fields.

```json
{
  "meta": {
    "session": {
      "provider": "claude-code",
      "id": "33333333-3333-4333-8333-333333333333"
    }
  }
}
```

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

### Shared comments

`get_comments` and `reply_to_comment` operate on explicitly shared comment threads attached to Markdown or HTML documents. Every call verifies library access, root folder identity, exclusions, symlink containment and the canonical relative path before reading stored comments and again before returning results.

#### Access and write versus reply

- **Off.** Keeps a library hidden from MCP and returns `access_denied` for all document and comment calls.
- **Read Only (`read_only`).** Allows `get_comments` alongside read and discovery tools. Calling `reply_to_comment` returns `write_access_required`.
- **Read & Write (`read_write`).** Allows `get_comments`, `reply_to_comment`, file writes and `request_review`.
- **Replying versus writing.** `reply_to_comment` appends one `agent` message to an existing shared thread in local app storage. It commits immediately with no `preview` flag or `meta` argument, leaves file bytes untouched and creates no **Inbox** entry. File writes (`create_document`, `update_section` and `replace_report`) default to preview mode, accept optional `meta`, update files atomically when `preview` is `false` and queue changed documents in your **Inbox**.

#### What stays local and human-only

Shared comment threads live in local app storage outside your library folders, separated from private notes. Private notes, unshared highlights, local editor drafts, revision approval state, thread resolution timestamps, surrounding anchor context (`prefix`, `suffix`, UTF-16 ranges and anchor surface kind), host paths, excluded paths and unshared libraries stay local and never appear in MCP responses, even with a `read_write` grant.

When Neon Ink observes a deletion, it archives the document’s shared threads. An agent cannot read or reply to them, even if the original file returns to the same path. A reviewer can restore them from **Review** after Neon Ink verifies the restored revision.

Starting a comment thread, choosing which quotes and notes to share, resolving or reopening a thread, reattaching a **Missing** or **Ambiguous** anchor and granting or revoking exact-version approval stay human-only actions in Neon Ink. Every reply posted through `reply_to_comment` records `author` as `agent` and preserves the thread’s current `is_resolved` state.

#### Reading threads and pagination (`get_comments`)

Pass `include_resolved` as `false` to list only unresolved threads (default `true`). Matching threads are sorted by earliest message timestamp ascending, with lowercase `thread_id` as tie-breaker, and paged with `limit` (1 to 100, default 50) and `offset` (0 to 100,000, default 0). Use `max_messages_per_thread` (1 to 100, default 50) to cap how many recent messages each thread includes.

The response returns `library_id`, canonical `path`, `format` (`markdown` or `html`), current `revision`, `threads`, `total_count`, `limit`, `offset`, `has_more` and `truncated`. `truncated` is `true` when `has_more` is `true` or when any returned quote, message list or message body was capped. Each thread includes `thread_id`, `anchor` (containing only `quote`, capped at 4 KiB UTF-8, and `anchored_revision`), `is_resolved`, `messages` (up to `max_messages_per_thread` most recent messages in chronological order), `message_count` and `messages_truncated`. Each message includes `message_id`, `author` (`human` or `agent`), `body` (capped at 32 KiB UTF-8) and an ISO-8601 `created_at` timestamp.

The following `get_comments` arguments fetch open threads on a Markdown plan with synthetic IDs.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "plans/migration.md",
  "include_resolved": false,
  "limit": 20,
  "offset": 0,
  "max_messages_per_thread": 10
}
```

A `get_comments` response returns the live file revision, bounded thread context and pagination fields.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "plans/migration.md",
  "format": "markdown",
  "revision": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "threads": [
    {
      "thread_id": "44444444-4444-4444-8444-444444444444",
      "anchor": {
        "quote": "Rollout uses staged blue-green cutover.",
        "anchored_revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      },
      "is_resolved": false,
      "messages": [
        {
          "message_id": "55555555-5555-4555-8555-555555555555",
          "author": "human",
          "body": "How do we roll back if the cutover fails?",
          "created_at": "2026-07-28T14:20:00Z"
        }
      ],
      "message_count": 1,
      "messages_truncated": false
    }
  ],
  "total_count": 1,
  "limit": 20,
  "offset": 0,
  "has_more": false,
  "truncated": false
}
```

#### Replying and conflicts (`reply_to_comment`)

`reply_to_comment` requires `library_id`, `path`, `expected_revision`, `thread_id` and a non-blank `body` without NUL bytes up to 16 KiB (16,384 UTF-8 bytes). Leading and trailing whitespace is trimmed on save. Each thread holds up to 200 messages, including the original comment. Once the thread is full, a reply returns `payload_too_large` and leaves the thread unchanged.

Neon Ink checks `expected_revision` against the live file and rechecks server state, write access, root identity, exclusions, canonical path and live file bytes inside the store lock right before saving. If the document changed on disk, the call returns `conflict` with `current_revision` so the agent can reread the document and threads before retrying. A missing `thread_id`, or one belonging to another document or library, returns `not_found` without disclosing whether that thread exists elsewhere.

A successful call returns `library_id`, canonical `path`, `format`, the verified `revision`, the updated `thread` (with up to 50 recent messages) and the appended `reply` message. The following `reply_to_comment` arguments answer a question on a standalone HTML report using synthetic IDs.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "reports/benchmark.html",
  "expected_revision": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
  "thread_id": "66666666-6666-4666-8666-666666666666",
  "body": "The p99 spike came from single-threaded WAL checkpointing during write bursts. I can regenerate the report with a per-phase breakdown."
}
```

## Errors

Check the endpoint and port if the connection fails. If authentication fails, check the bearer header and replace any stale token. The protocol version and request metadata must match the current specification.

A failed tool call sets `isError` to `true` and returns a structured error. A conflict includes the current revision so the agent can reread the file.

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

See the [architecture](architecture.md) for how reads, atomic writes and durable review requests fit alongside the Mac reader, and the [roadmap](../ROADMAP.md) for the broader project plan.
