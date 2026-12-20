# Neon Ink feature catalog

The [product vision](../PRODUCT.md) explains who Neon Ink is for. This catalog covers the current reader, planned v1 work and longer-term ideas. Check the [roadmap](../ROADMAP.md) for delivery status.

Two workflows should feel equally natural. Open years of existing notes and find a paragraph without setting up an agent. Or ask an agent for a report, review it in Neon Ink and follow the revisions as they arrive.

## Reading

- Choose fonts, size, line spacing and reading width. Use a distraction-free mode that hides the sidebar and other controls.
- Pair independent light and dark themes, including a sepia option. Preview, customize, import and export [themes](themes.md) from the first build.
- Navigate with a floating outline, collapsible sections, back and forward history, tabs, split views and pinned documents.
- Show reading progress and restore a paragraph after reopening, resizing or an external edit.
- Support native selection across blocks, Find, keyboard navigation and VoiceOver.
- Highlight syntax, copy code in one click, expand wide tables, scroll them horizontally and zoom images or diagrams.

## Libraries and discovery

- Add directories in place. Browse a whole repository, a project’s documentation folder or a personal collection. Customize each library’s name, icon, color, order and exclusions.
- Watch for changes, remember each library’s reading position and reconnect missing folders. Removing a library leaves the files alone.
- Search one library or all libraries. Offer full-text search, fuzzy filenames and Quick Open with ⌘K. Include paths to distinguish identically named notes.
- Organize with favorites, recents, pins, nested tags such as `#projects/neonink`, YAML frontmatter and smart collections built from saved filters.
- Follow relative Markdown links and wiki links. Find backlinks, broken links and unlinked mentions.
- Drag files between folders and preview link updates before moving or renaming a document.
- Start from templates, create daily notes and capture a thought with a global shortcut.

## Inbox and review

Your **Inbox** is dedicated to agent submissions. A Markdown plan and a standalone HTML report can each go through the full review cycle. When an agent saves a new or revised document through Neon Ink, it appears in your **Inbox** automatically. An agent that writes directly to a shared library can also request review for that revision, while previews and your own edits stay out of your **Inbox**.

- Keep one pending entry per document in your **Inbox**, let follow-up review requests add an optional title, note, agent label or session reference without creating duplicate items, and mark later personal edits to a pending submission as **Modified since submission**.
- Use **Recently Changed** to browse edits from any source across your libraries, sorted by modification time.
- Show what changed since the last read using inline or side-by-side differences. For regenerated reports, offer the earlier and current previews when available.
- Keep reading, review and future approval separate. Opening a document marks it read, marking a revision reviewed is an explicit action, and only the human reviewer will be able to approve a revision once approval ships. Resolving a thread leaves approval unchanged.

## Annotations and feedback (planned for v1)

Select a paragraph, highlight it and ask a question. An authorized agent can read a shared thread, respond and submit an updated document. The reviewer sees the changes and can accept or reject suggested edits before resolving the thread.

- Anchor comments to headings, paragraphs or selections. Keep open and resolved threads discoverable.
- Distinguish private highlights and notes from feedback explicitly shared with agents.
- Explore Markdown sidecar files for portable shared comments. Keep private annotations outside agent-accessible roots. Preserve feedback when an HTML report is regenerated.
- If a passage disappears or matches more than once, flag the comment for reattachment.

## Rich documents and embeds

| Format | Proposed experience |
| --- | --- |
| Markdown | Native reading and source editing, including tables, tasks and code |
| HTML | Standalone reports and presentations with isolated previews and opt-in interactivity |
| Mermaid | Deferred, cached diagrams with zoom, fullscreen and source fallback |
| STL | Cached thumbnails and an interactive 3D viewer with orbit and zoom |
| SVG and images | Scalable illustrations, image galleries, zoom and metadata |
| PDF | Native PDFKit viewer |
| CSV and TSV | Sortable, filterable tables |
| JSON and YAML | Collapsible structured data explorer |
| Source code | Syntax-highlighted file viewer |
| LaTeX | Rendered equations |
| GeoJSON | Interactive maps |
| Excalidraw | Drawing previews |

A design note could embed sibling assets using optional wiki-style syntax. Ordinary relative links should also work.

```markdown
# Print iteration 3

![[gutter-hook-v3.stl]]
![[print-results.csv]]
![[comparison.html]]
```

Embedded HTML follows the same trust rules as a standalone report. A library link cannot bypass access restrictions.

## Writing

- Switch between rendered content and Markdown source at the current paragraph. Explore live formatting, focus and typewriter modes.
- Add slash commands, automatic list continuation, interactive checkboxes and table editing.
- Complete links and filenames, manage pasted images and edit frontmatter.
- Support undo, autosave, local revision history, draft recovery and conflict review when another writer changes the file.
- Export to HTML and PDF.

## Agent tools

Enable the [embedded MCP server](mcp.md) in Neon Ink and choose read-only or read/write access per library. Closing the reader window leaves the app in the menu bar. Pause access there or quit to disconnect. The table includes ideas beyond the current tool set.

| Task | Candidate tools |
| --- | --- |
| Discover | `list_libraries`, `list_documents`, `search` |
| Read | `read_document`, `get_outline`, `read_section` |
| Write | `create_document`, `update_section`, `append`, `replace_report` |
| Organize | `move_document`, `rename`, `tag` |
| Explore links | `get_backlinks`, `find_related`, `find_broken_links` |
| Review | `request_review`, `get_comments`, `resolve_comment` |
| Inspect history | `get_changes`, `get_revision`, `diff` |
| Present | `open_document`, `reveal_section` |
| Manage assets | `list_assets`, `attach_asset`, `get_metadata` |

An agent could open a proposal directly at “Alternatives” after finishing its research. Opening a document should respect user preferences and never grant script execution. See [architecture](architecture.md) for revision checks, file replacement and trust boundaries.

## Mac integration

Explore Finder Quick Look, a Share extension, Spotlight, Apple Shortcuts, Services, menu bar capture, deep links and a command-line interface. Example commands for the proposed CLI follow.

```sh
neonink open ./plan.md --heading "Implementation"
neonink review ./comparison.html
neonink search "authentication migration"
```

## Priorities

- **Core v1 workflow** — reading, libraries, themes, full-text search, Quick Open, Markdown editing, HTML reports, Inbox, annotations, shared agent feedback over MCP, revision comparisons and human approval.
- **Also in the v1 roadmap** — backlinks, Mermaid diagrams and STL previews.
- **Follow-up candidates** — tabs, CLI, deep links, tags, smart collections, PDF, structured data and additional embeds.
- **Longer term** — knowledge graph, semantic search and iPhone and iPad clients.
