# MCP tools

Ask your agent to run `tools/list` to see which tools and arguments your app supports. Saving changes, replying to comments and requesting review require a `read_write` grant. For web research, connect a separate research tool to your agent. Neon Ink keeps [Exa searches and previews](../guides/collect.md#use-exa-for-previews) in the app.

Starting a thread, resolving or reopening it, reattaching an anchor and approving a revision remain human decisions in Neon Ink.

For setup and transport, see [MCP server and errors](mcp.md). For thread access and replies, see the [shared comment protocol](comments.md).

## Arguments and defaults

All wire names and fields use `snake_case`. Omit unused optional fields. A client that checks the schema may reject `null`. The server treats `library_id: null` in `search` and `list_tags` as an omitted filter, so both tools can return results from all shared libraries. To limit results to one library, supply its UUID. For writes, `preview: null` defaults to `true`.

Unknown fields, missing or null required arguments and malformed UUIDs return `invalid_arguments`. `library_id` and `thread_id` are UUID strings, `path` is a forward-slash relative path inside the library (no leading `/`, `~`, `\`, `.`, `..` or control characters), and `revision` and `expected_revision` are lowercase 64-character SHA-256 hex digests of the actual file bytes.

## Read and discovery tools

| Tool | Required arguments | Optional arguments | Purpose |
| --- | --- | --- | --- |
| `get_markdown_guide` | None | None | Returns the installed [Markdown reference](../../Sources/NeonInkDesktop/MarkdownGuide.md) in `markdown` without reading library files. Available in 1.0 beta 23 or later. |
| `list_libraries` | None | None | Lists explicitly shared libraries (`library_id`, `display_name` and `access_level` set to `read_only` or `read_write`). |
| `list_documents` | `library_id` | `path_prefix`, `format`, `limit`, `offset` | Lists Markdown and HTML documents in one shared library. Files in iCloud can appear without a revision. `incomplete: true` means some entries were unavailable. `truncated` only describes pagination. |
| `list_tags` | None | `library_id`, `prefix`, `limit`, `offset` | Lists nested Markdown tags and document counts in one shared library or all shared libraries. |
| `search` | `query` | `library_id`, `path_prefix`, `format`, `limit` | Searches local documents by text and tags. Use a relative folder such as `Trips/` to narrow the search. |
| `get_metadata` | `library_id`, `path` | None | Checks availability and returns details about the saved document without sending its body. |
| `get_outline` | `library_id`, `path` | None | Returns the document format and current `revision`. Markdown outlines include headings, occurrence counts, byte ranges and revision-bound `section_id` values. HTML has an empty section list. |
| `read_document` | `library_id`, `path` | `max_bytes` | Reads document text and returns its current `revision`, `byte_count` and `truncated` flag. |
| `read_section` | `library_id`, `path`, `section_id` | None | Reads one Markdown section (heading through nested content up to the next same-or-higher heading). |
| `get_backlinks` | `library_id`, `path` | `limit` | Lists locally available documents in the shared library that link to the target document. |
| `get_comments` | `library_id`, `path` | `include_resolved` (default `true`), `limit` (default `50`), `offset` (default `0`), `max_messages_per_thread` (default `50`) | Lists explicitly shared comment threads anchored to a Markdown or HTML document with current `revision` and bounded messages. |

**Find notes by tag.** Try `tag:travel -tag:archived blue hour` to find travel notes about blue hour and skip archived ones. A parent matches descendants, so `tag:travel` finds `#Travel/Iceland`. Combine `tag:travel tag:photo` to require both. Use `is:untagged` for documents without tags, including HTML. Search for `"tag:travel"` in double quotes to find those literal words. Tag-only matches have an empty snippet and no line or section target.

Search also accepts [task, attachment and date filters](../guides/search-filters.md) such as `has:task -has:attachment modified:7d` within the same shared libraries and paths.

`list_tags` reads inline tags and YAML `tags` from saved Markdown. Each row in `tags` has a normalized `path` and a `document_count`. A file tagged with both `#Travel/Iceland` and `#Travel/Norway` counts once under `travel`. Results sort by path. Use a case-insensitive `prefix` such as `tra` or `travel/` (up to 512 UTF-8 bytes). The response includes `total_count` before pagination. Set `limit` from 1 to 500 (default 100) and `offset` from 0 to 100,000 (default 0).

For both tools, `incomplete: true` means some files could not be checked. `truncated: true` means more results matched than the page could show. Both can be true at once.

**Backlinks.** `get_backlinks` checks Markdown and HTML links, wiki links, aliases and note embeds. It skips ambiguous targets. A Markdown link without an extension can match `.md`, `.markdown`, `.mdown` or `.mkd`. The response includes `target_revision` and each source’s `source_revision`. The first match still supplies `link_text` and `context`. Each source lists up to 16 occurrences in `references`, with `raw_href`, a one-based `line` (zero if unknown), nearby text and any `fragment`. Check `references_truncated` for shortened details and `truncated` for omitted documents. Either limit or a skipped, unavailable source sets `incomplete`. Aliases are available only from readable notes.

**Check one file.** Pass the `library_id` and relative `path` from a search result to `get_metadata`. For a local file it returns the saved revision, title, size in bytes, modification date, tags and aliases. The response omits the body, arbitrary YAML fields and private app data. A Markdown result can include a `note_url` to share with the reader, such as a link to a plan that needs their attention. The link works on a Mac with that library connected. The tool never opens a window.

Metadata uses the same 2 MiB input limit as a document read. A title can take up to 1,024 UTF-8 bytes. Results include up to 256 tags and 64 aliases. Check `truncated` for shortened results. HTML files have empty tag and alias lists.

**iCloud Drive.** Agent tools never request a download. `list_documents` and `get_metadata` report `availability` as `local`, `cloud_only` or `downloading`. Only local files have a revision. Trust the size and modification date in a listing only for local files. Otherwise macOS may report details of a placeholder. For files still in iCloud, `get_metadata` omits content details, including tags and aliases. Reading a cloud-only note, checking or replying to its comments, moving it, updating it or requesting a review returns `service_unavailable`. Open it in Neon Ink, let it download and retry. If the file is already known to exceed the tool’s size limit, the call returns `payload_too_large` instead. Creating a new file at the same path returns `conflict` without a revision. Tag discovery, search and backlinks skip unavailable sources. Sharing a library never gives an agent permission to overwrite an offloaded file.

## Write and review tools (`read_write` grant required)

| Tool | Required arguments | Optional arguments | Format scope |
| --- | --- | --- | --- |
| `create_document` | `library_id`, `path`, `content` | `preview` (default `true`), `meta` | Markdown or HTML (create only, conflicts if file exists). |
| `move_document` | `library_id`, `path`, `destination_path`, `expected_revision` | `preview` (default `true`), `preview_id` (required to commit), `allow_unrepaired_links` (default `false`), `meta` | [Move or rename one Markdown note](#move-or-rename-a-note) in the same library. |
| `update_section` | `library_id`, `path`, `section_id`, `content` | `preview` (default `true`), `meta` | Markdown only. Replaces the section including its heading line. |
| `replace_report` | `library_id`, `path`, `expected_revision`, `content` | `preview` (default `true`), `meta` | HTML only (`.html`, `.htm`). Replaces the complete file atomically. |
| `request_review` | `library_id`, `path`, `expected_revision` | `meta` | Markdown or HTML. Checks the current bytes. A new request or added details can return `created: true`. Repeated requests for the same revision leave at most one pending entry and never reopen a reviewed revision. |
| `reply_to_comment` | `library_id`, `path`, `expected_revision`, `thread_id`, `body` | None | Markdown or HTML. Appends an `agent` reply to an existing shared thread after verifying `expected_revision`. Leaves document bytes and **Inbox** unchanged. |

## Move or rename a note

Ask your agent to “Preview moving `Inbox/Day one.md` to `Trips/Arrival.md` and show me which links would change.” To rename a note in place, keep the folder and change just the filename. Use the same extension and an existing folder in the same writable library. Neon Ink won’t overwrite another file, move folders, delete notes or move notes between libraries through MCP.

1. Get the current `revision` from `get_metadata`. Pass it as `expected_revision` to `move_document` with the original `path` and the new `destination_path`. Both paths start at the library folder. Leave `preview` on.
2. Check `link_changes`. Each row shows the referring note, the link and whether it would break or point somewhere else. Neon Ink will apply each listed `replacement` to the referring note. Links without a replacement need attention. For instance, a relative link inside the moving note may stop working in its new folder. `skipped_count` reports items Neon Ink couldn’t check. An incomplete scan turns off automatic repairs.
3. If `requires_link_consent` is true, review the risk with the person who requested the move. Only include `allow_unrepaired_links: true` if they agree to leave those links unchecked or unrepaired.
4. To save, repeat the request with `preview: false` and the returned `preview_id`. If the files or permissions changed, start with a fresh read and preview. If Neon Ink reports a conflict, check for unfinished edits, pending review requests or an occupied destination.

For the command line, set `DOC` to the library and path. Run `metadata` first and set `REV` to the `revision` it returns before running `move`.

```sh
DOC="Work:Inbox/Day one.md"
neonink metadata "$DOC" --json
neonink move "$DOC" --to "Trips/Arrival.md" --revision "$REV" --json
```

After reviewing the preview, set `PREVIEW_ID` to its `preview_id` and save the approved move.

```sh
neonink move "$DOC" --to "Trips/Arrival.md" --revision "$REV" --apply --preview-id "$PREVIEW_ID" --json
```

When `applied` is true, use `destination_path` from now on. The note’s contents, `resulting_revision` and approval stay the same. Its comments and reading position follow it. The move appears in **Changes**. Only saved link repairs create new revisions and can trigger automatic review. Look in `repairs` for their revisions and review status. If `remaining_repairs` lists files, the note already moved. Check those files individually and leave the move alone.

## Did the save reach Inbox?

A successful save and a review request have separate results. Previews leave out both `review_queued` and `review_warning`.

- **Queued.** `review_queued` is `true`. Neon Ink accepted the request. If the file changes before delivery, Neon Ink can drop the stale request. Reread the file and call `request_review` only if you want the current revision reviewed. Don’t repeat the save.
- **Quiet or unchanged.** `review_queued` is `false` with no warning. The save didn’t queue a request.
- **Saved with a warning.** `applied` is `true` and `review_queued` is `false`. Read `review_warning`. If the file changed again, reread it before requesting review. For other delivery failures, call `request_review` with the returned `path` and use `resulting_revision` as `expected_revision`. Don’t write the file again.

Tool annotations set `destructiveHint` to `true` on `move_document`, `update_section` and `replace_report` because they can change existing paths or content. Additive tools (`create_document`, `request_review` and `reply_to_comment`) and all read-only tools set `destructiveHint` to `false`.

## Submission metadata (`meta`)

`create_document`, `move_document`, `update_section`, `replace_report` and `request_review` accept an optional `meta` tool argument inside `params.arguments`. This is separate from the JSON-RPC protocol `params._meta` object.

| Field | Type | UTF-8 byte limit | Purpose |
| --- | --- | --- | --- |
| `meta.title` | string (optional) | 160 | Short summary shown on the Inbox submission. |
| `meta.message` | string (optional) | 1,000 | Note explaining what changed or what to review. |
| `meta.agent` | string (optional) | 80 | Self-reported agent name. |
| `meta.session` | object (optional) | None | Originating agent chat reference. |
| `meta.session.provider` | string (required in session) | 64 | Provider identifier (for example `codex` or `claude-code`). |
| `meta.session.id` | string (required in session) | 256 | Originating chat identifier or UUID from the agent app or CLI. |

Include `meta.session` only when you know both the provider and the original chat ID. In the CLI, use `--session-provider` and `--session-id` together or omit both. Keep transcripts and secrets out of these details.

For the same revision, you can update the title, message or agent independently. Omitting the session keeps the previous one. A new session replaces both values together. An automatic submission can fill in missing details but can’t replace a session you supplied in an explicit review request.

When `request_review` returns `created: false`, Neon Ink already has the submission. The `status: "pending"` field is kept for compatibility. It doesn’t tell you whether the person has reviewed the revision. Repeating the same request leaves a reviewed revision out of the pending **Inbox**.

Neon Ink stores `meta` in local app storage outside your library folders and treats every field as self-reported context. It never automatically launches external applications or executes shell commands from `meta`. For an existing request, a follow-up `request_review` call for that revision can add `meta` fields to the existing pending entry without creating a duplicate item.

- **`codex`.** Neon Ink builds a `codex://threads/<uuid>` link from the thread UUID in `session.id` ([Codex app commands](https://developers.openai.com/codex/app/commands/)).
- **`claude-code` or `claude`.** A UUID in `session.id` enables a copy-only `claude --resume <uuid>` command ([Claude Code CLI reference](https://code.claude.com/docs/en/cli-reference)).
- **Other providers.** Neon Ink offers copying `session.id` only.

`meta.session.id` accepts up to 256 UTF-8 bytes as a UUID or an ASCII identifier starting with a letter or digit and using only letters, digits, `-`, `.` and `_`. `meta.session.provider` uses the same ASCII identifier shape up to 64 UTF-8 bytes. A partial session, invalid identifier or extra field such as `url` returns `invalid_arguments`. Values over the byte limits return `payload_too_large`.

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
      "id": "22222222-2222-4222-8222-222222222222"
    }
  }
}
```

For a Claude Code session, you can leave out the title, message and agent.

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

A content preview includes a diff and the proposed `resulting_revision`. For `create_document`, `previous_revision` is `null`. This `update_section` preview shows both revisions with shortened digests.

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
