# Proposed architecture

Neon Ink opens multiple directories in place. Each directory is a library. External editors can update files at any time. Agents using MCP can work while the reader window is closed as long as Neon Ink is running and access is enabled. The files on disk remain authoritative.

## Components

| Component | Responsibility |
|---|---|
| Mac app | SwiftUI library navigation, AppKit reader, TextKit 2 source editor and review UI |
| Shared Swift package | Root permissions, relative paths, file revisions, Markdown structure, search and writes |
| Local MCP server | An opt-in Streamable HTTP endpoint in the Mac app, sharing its access store and review queue |
| Local SQLite index | Rebuildable titles, headings, text search, outgoing links and backlinks |
| Preview services | Mermaid snapshots through WebKit, HTML previews in a separate web view and STL rendering through Model I/O and Metal |

## Server lifecycle

The app owns one server across all reader windows. The server is off by default. When enabled it stays available in the menu bar after the last window closes. Pause, token changes and Quit close open HTTP and subscription streams. Launch at login is a separate choice for an installed app.

SwiftNIO listens only on IPv4 loopback. Requests pass through host, origin and bearer-token checks before the [Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk) handles the stateless `2026-07-28` protocol. Each POST supplies its own protocol metadata. A `subscriptions/listen` POST can stay open to receive server-sent events about changes to `neonink://libraries`. Grant changes affect the next read. Only shared catalog changes wake subscribers. A pending write rechecks the endpoint lifetime when it takes the document lock and before the atomic rename. The review queue rechecks that lifetime and the current grant after acquiring its lock.

The app and tools use the same grant store and review queue. MCP reads use the live filesystem within each authorized root. The reader maintains a separate rebuildable search index. A review request wakes the app in process and is also saved outside the library so an interrupted scan can resume on relaunch. See the [setup and transport guide](mcp.md).

## Library boundaries

**Add Library** registers a directory and its descendants. A project is an ordinary library. **All Libraries** combines results and has no directory of its own. Creating a note from that view requires a destination library.

- Persist a stable library ID, folder reference, display name, sidebar order, exclusions and last reading location outside the source tree. Renaming a sidebar entry changes only its label.
- Scan recursively for supported documents. Skip version control internals, dependency trees and build output by default. Let people adjust exclusions per library. Establish a baseline on first scan so existing notes do not flood change tracking, keep ordinary filesystem edits out of your **Inbox**, and surface recent file updates from any source in **Recently Changed**.
- Scope document paths, index queries and watch events by library ID. Show the library and relative path in search results. Resolve relative links from the containing document.
- Detect duplicate folders by filesystem identity. For the first build, explain overlapping roots and offer to navigate to the existing subtree instead of indexing it twice.
- If a folder becomes unavailable, retain its registration and offer Reconnect. On removal, stop watching it, revoke agent access and remove it from search. Never delete or move source files as part of library management.
- Keep Mac app access independent of MCP grants. Only explicitly shared libraries are visible to an agent. Enforce scope for search, backlinks, assets and resolved paths as well as writes. A link in a shared document cannot grant access to another library.

## Opening and reading a document

1. Resolve the document within an authorized root. Inspect file size before allocating a full buffer and check the decoded UTF-8 byte count before handing text to MarkdownKit.
2. Use selectable MarkdownKit with an explicit parser budget. Begin by supporting the tested 2 MiB case. For oversized input or failed rendering, explain the issue and offer a bounded source preview with access to the original file. Never save a partial preview over a document.
3. Restore the last heading and nearby text anchor. Use the heading path and surrounding text to recover after edits above the viewport.
4. Reuse prepared content by revision, width, typography and appearance. Cancel obsolete work when switching documents. Measure actual presented frames before choosing a separate large-file strategy.

## Appearance from the first build

Use one app-level theme store for [appearance settings](themes.md). Resolve the active light or dark selection into named colors shared by SwiftUI, AppKit, MarkdownKit and the editor. Use the same resolver for preview cards and documents. Store preferences and imported themes outside the library.

Keep layout metrics separate from palette values. Reuse parsed content on color changes, refresh styled text and key color-dependent snapshots by the resolved colors they use. Changing a sidebar accent alone should leave diagram snapshots valid. When typography changes, remeasure and restore the reading anchor.

## An agent updates a section

The MCP interface exposes search, outlines, section reads and backlinks. An outline returns section identifiers scoped to the document revision. Reads return the current revision and enough context to distinguish repeated headings.

For a write, the agent supplies the expected revision and a replacement range identified by section. The shared package checks that the target remains inside a writable root, rereads the file and prepares a diff. Preserve all bytes outside the selected range. Coordinate cooperating writers, recheck the revision before replacing the file atomically and return the resulting revision. On conflict, return a fresh revision and require a new read. Atomic replacement alone cannot prevent a race with an uncoordinated external writer.

The app coalesces filesystem events and rereads changed files. If a human has an unsaved draft, keep it and offer a comparison. Otherwise refresh the reader, preserve its anchor and mark changes since the last read. Reconcile the index when reopening the library and validate search results against disk before edits.

Keep personal reading state and recovery drafts separate from disposable caches. A revision hash detects a change. Showing a historical diff also requires a previous snapshot or available version history. Define snapshot retention and clearing controls before shipping change review.

## An agent submits a report

Your **Inbox** is dedicated to agent submissions, covering both Markdown documents and standalone HTML reports. When an agent creates or revises a document through Neon Ink, that submission enters your **Inbox** automatically. Previews, unchanged or failed writes, and ordinary filesystem edits stay out of your **Inbox**. An agent with write access can also write a file directly to an authorized library and submit it through `request_review` using its relative path and current revision. One example is a benchmark report with interactive charts in a single HTML file. No companion Markdown file is required.

Treat HTML as a complete file for replacement. Apply the same root checks and revision safeguards as Markdown edits. Store submissions and any optional self-reported submission metadata durably in local app storage, outside user documents and outside the disposable search index, so the app can pick them up after launch. Treat those fields as unverified context and never launch external applications or run shell commands from them. Keep one pending entry per document in your **Inbox**. A follow-up `request_review` call can add submission details to an existing automatic entry without creating a duplicate. If a person later edits a pending submission, keep the entry in your **Inbox** and mark it **Modified since submission**. Edits from any source across libraries appear in **Recently Changed**, sorted by file modification time. Opening a file marks it read, an explicit review action marks that revision reviewed, and planned human approval remains separate. A replacement can never inherit review or script permissions from its predecessor.

Show the report in the isolated preview. An agent’s review request grants no permission to run scripts. Keep feedback separate from the HTML so the agent can regenerate the report without overwriting comments.

## Rich content

- **Mermaid** — Return a cached image or a sized placeholder immediately. Prioritize visible misses, then prepare recently changed diagrams while idle. Use bundled Mermaid.js in a dedicated reusable WKWebView. Keep WebKit calls on the main actor and await completion outside document layout. Cache by source, renderer version, theme, scale and width. Discard stale results, preserve the reading anchor and show source on failure.
- **HTML** — Start with scripts and remote requests disabled. Allow an explicit trusted mode in a separate nonpersistent WKWebView. Restrict local assets, navigation and network access. Expose no native filesystem or MCP bridge to page scripts.
- **STL** — Support standalone files and relative links in Markdown. Generate thumbnails asynchronously using a shared Metal pipeline. Open a live viewer on demand. Ask for scale before presenting physical dimensions because STL has no unit metadata.

Store generated previews outside the library with bounded memory and disk usage. The reader reconciles external changes on the next launch. No renderer or MCP server runs after Quit.
