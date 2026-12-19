# Neon Ink roadmap

See the [feature catalog](docs/features.md) for the broader backlog and ideas still awaiting a milestone.

**Proposed sequence for v1.** The first milestone should be useful on its own. The next three complete the everyday workflow of reading a document, reviewing an agent’s changes and making a correction. The final two expand the formats we can read and prepare the app for release.

## 1. Read across existing libraries

- [ ] Build a SwiftUI Mac app with a folder sidebar, document list and selectable Markdown reader.
- [ ] Add multiple directories as persistent libraries. Support a notes folder, a whole repository or just its docs subtree. Let people rename, reorder, reconnect and remove sidebar entries without modifying the directories.
- [ ] Browse nested folders and use Quick Open by filename within one library or across All Libraries. Show the library and relative path for duplicate names.
- [ ] Restore the last document and reading position independently for each library.
- [ ] Ship [themes](docs/themes.md) with the first reader. Include separate light and dark picks, system switching, preview cards, an extended palette and live customization.
- [ ] Create, duplicate, import and export custom themes. Keep typography and reading width independent of color.
- [ ] Open an existing folder in place. Support headings, lists, code, tables, local images and relative links.
- [ ] List standalone HTML reports alongside Markdown and open them in an isolated, script-free preview.
- [ ] Add an outline, Find, keyboard navigation and reading position restoration.
- [ ] Check input size before rendering and offer a source view when rich rendering cannot proceed.

**Ready when** someone can add two folders containing identically named notes, open the right one, copy text across blocks, switch libraries and relaunch at the same paragraph. Removing either library must leave both directories unchanged. This workflow requires no agent setup. Switch system appearance and confirm the chosen pair survives relaunch. Round-trip a custom theme without losing the current paragraph. Verify the final heading of a 2 MiB test document and measure trackpad scrolling on a real display.

## 2. Follow changes and find things

- [ ] Share file discovery, document identity, revision checks and link resolution in a Swift package.
- [ ] Index titles, headings, text and backlinks in a rebuildable local SQLite database.
- [ ] Support library-specific exclusions and full-text search within one library or across all connected libraries.
- [ ] Handle external saves, renames, deletions and changes made while the app was closed.
- [ ] Build a review inbox for new and changed Markdown and HTML files. Treat the initial scan as a baseline so existing notes do not flood the inbox. Track unread and reviewed revisions separately.
- [ ] Preserve the reading anchor during reloads and show changes since the last read.

**Ready when** an external editor can insert a section above the current paragraph without losing the reader’s place. Removing the index and rebuilding it recovers search and backlinks without touching source files or reading history.

## 3. Let an agent maintain the library

- [ ] Ship a standalone local MCP server over stdio with per-library access. Start with no libraries shared. Allow explicit read-only or read/write grants.
- [ ] Start with search, outlines, section reads and backlinks. Return a revision with each read.
- [ ] Add opt-in creation and section updates with previewable diffs, revision checks and atomic file replacement.
- [ ] Allow agents to create or replace complete HTML reports with revision checks on replacement. Accept review requests for either format, including files written directly to disk.
- [ ] Test stale reads, ambiguous headings, path traversal, symlink escapes and interrupted writes.

**Ready when** an agent cannot discover a private library through search, backlinks or direct paths. In a shared library, an agent can find and revise one section while Neon Ink is closed. A stale update returns a conflict and preserves the newer file. The reader shows the change on the next open. An agent can also submit a standalone HTML report for review, and updating it makes the new revision pending again.

## 4. Write and review in Markdown

- [ ] Add a TextKit 2 source editor with undo, Markdown shortcuts and a jump back to the rendered paragraph.
- [ ] Preserve formatting, line endings and untouched source. Keep a recoverable draft when disk content changes.
- [ ] Show local and external edits side by side and let the writer choose how to reconcile them.

**Ready when** an agent edit during an unsaved human edit leaves both versions recoverable. Opening and closing a document without edits leaves its bytes unchanged.

## 5. Read rich documents

- [ ] Integrate the async Mermaid prototype with adaptive sizing, zoom, source fallback and a persistent cache.
- [ ] Add an explicit trusted mode for interactive HTML reports. Require a new trust decision when executable content changes.
- [ ] Generate STL thumbnails in the background and open a live Metal viewer with orbit and zoom.

**Ready when** prose appears before uncached diagrams finish, failed diagrams remain readable as source, and a changed asset refreshes without moving the reader. Test HTML isolation and exercise larger meshes in a live window.

## 6. Prepare the first release

- [ ] Create a redistributable benchmark corpus with prose, tables, code, diagrams and large files. Track first readable frame, scroll hitches, memory and cache behavior across releases.
- [ ] Test VoiceOver, keyboard-only use, light and dark appearance, window resizing and high refresh rate displays.
- [ ] Verify recovery from cache corruption, permission changes and interrupted saves. Document exactly what agents can access.
- [ ] Package, sign and notarize the app and server. Publish installation, MCP setup and removal instructions.

**Ready when** a fresh Mac can complete the read, agent update and human correction workflow from the published instructions, then uninstall with the library intact.

## Decisions to revisit

Keep one reader until [measurements](docs/research.md) justify another. Prototype progressive layout if opening large documents interrupts reading. Consider link-aware moves after single-file edits are dependable. Hosted sync, collaborative editing and mobile clients are outside the proposed first release.
