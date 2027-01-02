# Feature ideas

For the Mac app, see the [guides](https://neonink.app/guides/) and [release notes](releases.md). This list keeps ideas for future versions. Check the [roadmap](../ROADMAP.md) for milestones and the [product vision](../PRODUCT.md) for priorities.

## Reading and writing

- **Reading.** Split views, one-click code copy, expandable wide tables and image zoom.
- **Editing.** Typewriter mode, slash commands, automatic list continuation, editing cells directly in the rendered grid, frontmatter editing, local revision history and HTML or PDF export.
- **Review.** Portable Markdown sidecar files for shared comments and inline accept or reject suggestions.
- **Vaults.** Style callouts and highlights, preview embedded notes, sections and blocks in place and play local audio.

## Finding and organizing notes

- **Navigation.** Recents, YAML frontmatter filters, broken-link and unlinked-mention discovery, templates, daily notes and global quick capture.
- **Tags and filters.** Let the tag picker edit the YAML list. Show search filters as removable chips.
- **Discovery.** A knowledge graph and semantic search across notes.
- **Apple platforms.** Finder Quick Look, a Share extension, Spotlight, Apple Shortcuts, Services, menu bar capture and clients for iPhone and iPad.

## Additional file formats and embeds

| Format | Ideas for future versions |
| --- | --- |
| SVG and images | Scalable illustrations, image galleries, zoom and metadata |
| PDF | [Native previews, page links and search in scans](../ROADMAP.md#10-extended-file-handling) |
| CSV and TSV | Sortable, filterable tables |
| JSON and YAML | Collapsible structured data explorer |
| Source code | Syntax-highlighted file viewer |
| LaTeX | Rendered equations |
| GeoJSON | Interactive maps |
| Excalidraw | Drawing previews |

Ordinary relative links open local STL models. A future version could show interactive previews directly in a note.

```markdown
# Print iteration 3

![[gutter-hook-v3.stl]]
![[print-results.csv]]
![[comparison.html]]
```

Any future inline HTML preview would follow the same isolation and script settings as a standalone HTML file. A library link cannot bypass access restrictions.

## Agent tools

Ideas beyond the [current tools](developers/tools.md) include `append`, `tag`, `find_related`, `find_broken_links`, `get_changes`, `get_revision`, `diff`, `open_document`, `reveal_section`, `list_assets` and `attach_asset`.

For example, a future tool could open a proposal directly at “Alternatives” after finishing research while respecting user preferences and never granting script execution. See [architecture](architecture.md) for revision checks, file replacement and trust boundaries.
