# Shared comment protocol

`get_comments` and `reply_to_comment` operate on explicitly shared comment threads attached to Markdown or HTML documents. Every call verifies library access, root folder identity, exclusions, symlink containment and the canonical relative path before reading stored comments and again before returning results.

## Permissions for reading and replying

- **Off.** Keeps a library hidden from MCP and returns `access_denied` for all document and comment calls.
- **Read Only (`read_only`).** Allows `get_comments` alongside read and discovery tools. Calling `reply_to_comment` returns `write_access_required`.
- **Read & Write (`read_write`).** Allows `get_comments`, `reply_to_comment`, file writes and `request_review`.
- **Replying versus writing.** `reply_to_comment` appends one `agent` message to an existing shared thread in local app storage. It commits immediately with no `preview` flag or `meta` argument, leaves file bytes untouched and creates no **Inbox** entry. Content edits (`create_document`, `update_section` and `replace_report`) default to preview mode, accept optional `meta`, update files atomically when `preview` is `false` and request review automatically only if you turn on **Send every agent edit to Inbox**.

## What stays on the Mac

Shared comment threads live in local app storage outside your library folders, separated from private notes. Private notes, unshared highlights, unsaved edits, revision approval state, thread resolution timestamps, surrounding anchor context (`prefix`, `suffix`, UTF-16 ranges and anchor surface kind), host paths, excluded paths and unshared libraries stay local and never appear in MCP responses, even with a `read_write` grant.

When Neon Ink observes a deletion, it archives the document’s shared threads. An agent cannot read or reply to them, even if the original file returns to the same path. A reviewer can restore them from **Review** after Neon Ink verifies the restored revision.

Starting a comment thread, choosing which quotes and notes to share, resolving or reopening a thread, reattaching a missing or ambiguous quote and granting or revoking exact-version approval stay human-only actions in Neon Ink. Every reply posted through `reply_to_comment` records `author` as `agent` and preserves the thread’s current `is_resolved` state.

## Reading threads and pagination (`get_comments`)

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

## Replying and conflicts (`reply_to_comment`)

`reply_to_comment` requires `library_id`, `path`, `expected_revision`, `thread_id` and a non-blank `body` without NUL bytes up to 16 KiB (16,384 UTF-8 bytes). Leading and trailing whitespace is trimmed on save. Each thread holds up to 200 messages, including the original comment. Once the thread is full, a reply returns `payload_too_large` and leaves the thread unchanged.

Neon Ink checks `expected_revision` against the live file and rechecks server state, write access, root identity, exclusions, canonical path and live file bytes inside the store lock right before saving. If the document changed on disk, the call returns `conflict` with `current_revision` so the agent can reread the document and threads before retrying. Omitting `thread_id` or supplying a malformed UUID returns `invalid_arguments`. A valid UUID that doesn’t identify a shared thread on this document returns `not_found` without disclosing whether the thread exists elsewhere.

A successful call returns `library_id`, canonical `path`, `format`, the verified `revision`, the updated `thread` (with up to 50 recent messages) and the appended `reply` message. As with `get_comments`, `truncated` is `true` if Neon Ink shortened a quote or message body or omitted older messages. The following `reply_to_comment` arguments answer a question on an HTML benchmark report using synthetic IDs.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "reports/benchmark.html",
  "expected_revision": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
  "thread_id": "66666666-6666-4666-8666-666666666666",
  "body": "The p99 spike came from single-threaded WAL checkpointing during write bursts. I can regenerate the report with a per-phase breakdown."
}
```

[MCP tools](tools.md) · [MCP server and errors](mcp.md)
