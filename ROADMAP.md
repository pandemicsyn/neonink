# Neon Ink roadmap

Read the [product vision](PRODUCT.md) for the review workflow and the [feature ideas](docs/features.md) for work awaiting a milestone.

**[1.0 beta 23](docs/releases.md#10-beta-23)** includes a [Markdown guide](Sources/NeonInkDesktop/MarkdownGuide.md) that agents can read through MCP or from the command line.

[1.0 beta 22](docs/releases.md#10-beta-22) lets you [play a local MP4](docs/guides/attachments.md#play-a-local-mp4) in Read and Live and open Settings from the sidebar.

[1.0 beta 21](docs/releases.md#10-beta-21) fixed a crash when you pressed Escape while editing and added optional email updates during setup.

[1.0 beta 20](docs/releases.md#10-beta-20) added [tag browsing and suggestions](docs/guides/tags.md), syntax highlighting in Live and a scrolling improvement in Read.

[1.0 beta 19](docs/releases.md#10-beta-19) keeps [Ask](docs/guides/ask.md) beside your notes. Follow a source, dictate a follow-up or work with Codex or Claude Code across shared libraries.

[1.0 beta 18](docs/releases.md#10-beta-18) introduced setup suggestions. Neon Ink can suggest a model for each writing tool during [setup](docs/guides/writing-tools.md). Choose the tools you want or go straight to your notes. You can explore the Field Notes sample library at your own pace.

[1.0 beta 17](docs/releases.md#10-beta-17) added the Neon Ink drop to your menu bar when the [agent server](docs/mcp.md#set-up-access) is on. Click it to open your **Inbox** or pause agent access.

[1.0 beta 16](docs/releases.md#10-beta-16) expanded [Quick Open](#13-quick-open-and-saved-commands). Press ⌘K to preview a note, change a setting, ask about a passage or run a command you’ve saved.

[1.0 beta 15](docs/releases.md#10-beta-15) added dictation, voice edits, writing suggestions and usage history. Agents can move and rename Markdown notes in shared writable libraries after a preview.

[1.0 beta 14](docs/releases.md#10-beta-14) keeps Neon Ink in the Dock when you close its window and stops the title flickering when you click into a note.

[1.0 beta 13](docs/releases.md#10-beta-13) improved library updates, search and editor recovery.

[1.0 beta 12](docs/releases.md#10-beta-12) fixed a crash while editing and made setup easier to follow.

[1.0 beta 11](docs/releases.md#10-beta-11) added [smart collections and vault improvements](#7-navigate-and-organize-your-workspace), [Changes and optional review requests](#85-working-with-agents) and [new writing tools](#9-writing-and-everyday-editing).

**Up next** we’ll check [Claude Desktop and Cursor setup](#connect-an-agent). [Voice dictation and editing](#11-voice-dictation-and-editing) are ready for hands-on testing. We’ve also planned [PDF previews and text recognition](#10-extended-file-handling).

**The first six milestones shipped in 1.0 beta 1.** They cover reading, finding changes, sharing feedback, approving revisions, rich formats and release preparation. [1.0 beta 2](docs/releases.md) added side-by-side HTML comparison and improved reading, navigation and review. [1.0 beta 3](docs/releases.md) added [Live Preview](docs/guides/editor.md), guided setup, [themed landscapes](docs/themes.md#empty-reader) and in-app release notes. [1.0 beta 4](docs/releases.md) sped up revision comparisons and tightened checks on agent access. [1.0 beta 5](docs/releases.md) brings file and folder management, Obsidian and Bear imports, nested tags, wiki links, Finder and command-line opening. [1.0 beta 6](docs/releases.md) added on-demand downloads from iCloud Drive and clearer previews for moves and renames. [1.0 beta 7](docs/releases.md) brings Favorites, faster link previews and two new read-only [agent tools](docs/developers/tools.md).

[1.0 beta 8](docs/releases.md) added [research and source collection](#8-research-and-save-sources). Save a web page as Markdown, search from a passage with Exa and cite a source in your note. Neon Ink also remembers your reading mode when you reopen the same note.

[1.0 beta 9](docs/releases.md) added automatic saving in Live Preview and Source. Press **⌘N** to create a file in the selected folder. You can also cite a whole single-line bullet and see feedback beside the source you chose.

[1.0 beta 10](docs/releases.md#10-beta-10) sped up opening large libraries. The outline follows your reading position, and Neon Ink can finish an interrupted rename. Use the [command line](docs/developers/command-line.md) to search shared notes, read comments and preview edits from Terminal.

## 1. Read across existing libraries

- [x] Build a SwiftUI Mac app with a folder sidebar, document list and selectable Markdown reader.
- [x] Add multiple directories as persistent libraries. Support a notes folder, a whole repository or just its docs subtree. Let people rename, reorder, reconnect and remove sidebar entries without modifying the directories.
- [x] Browse nested folders and use Quick Open by filename within one library or across All Libraries. Show the library and relative path for duplicate names.
- [x] Restore the last document and reading position independently for each library.
- [x] Ship [themes](docs/themes.md) with the first reader. Include separate light and dark picks, system switching, preview cards, an extended palette and live customization.
- [x] Create, duplicate, import and export custom themes. Keep typography and reading width independent of color.
- [x] Open an existing folder in place. Support headings, lists, code, tables, local images and relative links.
- [x] List standalone HTML files alongside Markdown and open them in an isolated preview. Milestone 5 adds the JavaScript setting.
- [x] Add an outline, Find, keyboard navigation and reading position restoration.
- [x] Check input size before rendering and offer a source view when rich rendering cannot proceed.

**Ready when** someone can add two folders containing identically named notes, open the right one, copy text across blocks, switch libraries and relaunch at the same paragraph. Removing either library must leave both directories unchanged. This workflow requires no agent setup. Switch system appearance and confirm the chosen pair survives relaunch. Round-trip a custom theme without losing the current paragraph. Verify the final heading of a 2 MiB test document and measure trackpad scrolling on a real display.

## 2. Follow changes and find things

- [x] Share file discovery, document identity, revision checks and link resolution in a Swift package.
- [x] Index titles, headings, text and backlinks in a rebuildable local SQLite database.
- [x] Support library-specific exclusions and full-text search within one library or across all connected libraries.
- [x] Handle external saves, renames, deletions and changes made while the app was closed.
- [x] Build **Inbox** for agent submissions alongside **Recently Changed** for browsing edits from any source by modification time across libraries. Keep ordinary personal edits out of your Inbox and track unread and reviewed revisions separately.
- [x] Preserve the reading anchor during reloads and show changes since the last read.

**Ready when** an external editor can insert a section above the current paragraph without losing the reader’s place. Removing the index and rebuilding it recovers search and backlinks without touching source files or reading history.

## 3. Let an agent maintain the library

- [x] Embed an opt-in Streamable HTTP MCP server in Neon Ink with a menu bar control, Keychain credentials and per-library access. Start with no libraries shared. Allow explicit read-only or read/write grants.
- [x] Start with search, outlines, section reads and backlinks. Return a revision with each read.
- [x] Add opt-in creation and section updates with previewable diffs, revision checks and atomic file replacement.
- [x] Allow agents to create or replace complete HTML files with revision checks on replacement. Accept review requests for files written through Neon Ink or directly to disk. Store submission details outside user documents. This milestone sent every agent save to **Inbox**. [Milestone 8.5](#changes-and-optional-review) makes that a per-library choice.
- [x] Test stale reads, ambiguous headings, path traversal, symlink escapes and interrupted writes.

**Ready when** an agent cannot discover a private library through search, backlinks or direct paths. In a shared library, an agent can find and revise one section with the reader window closed and Neon Ink running in the menu bar. Quitting the app disconnects agents. A stale update returns a conflict and preserves the newer file. The reader shows the change on the next open. An agent can also submit a standalone HTML file for review, and a new agent update returns it to your Inbox when automatic requests are on.

**Verified locally** with a warnings-as-errors build, the full Swift suite including the reader corpus, HTTP integration checks and release-script tests. The [embedded server tests](Tests/NeonInkAppTests/MCPEmbeddedHTTPJourneyTests.swift) exercise the endpoint and check Inbox and reader state. See the [MCP setup guide](docs/mcp.md) to try it.

## 4. Write, annotate and review revisions

- [x] Anchor private notes and shared comments to Markdown passages or HTML selections. Preserve threads across revisions and flag missing or ambiguous anchors for reattachment.
- [x] Let authorized agents retrieve explicitly shared feedback and respond through MCP. Test that private notes stay inaccessible, even with library write access.
- [x] Compare a revision with the version under review. Keep read status, thread resolution and human approval separate. Require fresh approval after a change.
- [x] Add a TextKit 2 source editor with undo, Markdown shortcuts and a jump back to the rendered paragraph.
- [x] Preserve formatting, line endings and untouched source. Keep a recoverable draft when disk content changes.
- [x] Show local and external edits side by side and let the writer choose how to reconcile them.

**Ready when** a reviewer can share a question about a passage, receive an agent revision, inspect the changes, resolve the thread and approve that version. Repeat with a regenerated HTML file. Verify that private notes stay private, any later revision clears that approval, and a new agent submission returns previously reviewed work to your Inbox.

An agent edit during an unsaved human edit leaves both versions recoverable. Opening and closing a document without edits leaves its bytes unchanged.

**Verified locally** with a warnings-as-errors build and the full Swift test suite including the reader corpus. The [review acceptance tests](Tests/NeonInkAppTests/M4ReviewAcceptanceTests.swift), [MCP feedback journey tests](Tests/NeonInkAppTests/MCPFeedbackJourneyTests.swift), [HTML passage lifecycle tests](Tests/NeonInkAppTests/HTMLPassageLifecycleTests.swift), [editor session tests](Tests/NeonInkAppTests/MarkdownEditorSessionTests.swift) and [source codec tests](Tests/NeonInkTests/Editing/SourceTextCodecTests.swift) cover anchoring, shared feedback isolation, revision baselines, human approval, conflict recovery and byte preservation. See the [MCP setup guide](docs/mcp.md) and [architecture guide](docs/architecture.md) for workflow and storage details.

## 5. Read rich documents

- [x] Show Mermaid diagrams after the surrounding text, with adaptive sizing, zoom, source fallback and a persistent cache.
- [x] Run JavaScript automatically in isolated HTML previews, including after edits, using a Settings toggle on by default with no repeated trust prompts. Turning the setting off blocks it. Keep network, local asset, navigation and native bridge isolation intact and keep human approval separate.
- [x] Generate STL thumbnails in the background and open a live Metal viewer with orbit and zoom.

**Ready when** prose appears before uncached diagrams finish, failed diagrams remain readable as source, and a changed asset refreshes without moving the reader. Confirm isolated HTML previews run JavaScript automatically across revisions without repeated trust prompts when the default Settings toggle is on, block it when off, stay isolated and keep human approval separate. Exercise larger meshes in a live window.

## 6. Prepare the first release

- [x] Create a [redistributable benchmark corpus](script/README.md#reader-corpus) with prose, tables, code, diagrams and large files. Track first readable frame, scroll hitches, memory and cache behavior across releases.
- [x] Test [VoiceOver and keyboard navigation](docs/accessibility.md), light and dark appearance, window resizing and high refresh rate displays.
- [x] [Verify recovery](Tests/NeonInkTests/Recovery/M6RecoveryRegressionTests.swift) from cache corruption, permission changes and [interrupted saves](Tests/NeonInkAppTests/MarkdownEditorSessionTests.swift). Document [what agents can access](docs/agents/access.md).
- [x] Sign and notarize the app, its embedded server and the disk image. Publish [1.0 beta 1](docs/releases.md) with [installation and removal instructions](docs/install.md) and the [MCP setup guide](docs/mcp.md#set-up-access).

**Ready when** a fresh Mac can complete the read, comment, agent revision and approval workflow from the published instructions, then uninstall with the library intact.

**Reader checks** on an M4 Pro Mac mini covered VoiceOver announcements for filtered results, keyboard focus in notes and replies, diagram controls and resizing in light and dark appearances. We measured scrolling on a 144 Hz display. In five offscreen benchmark runs using the source for build 289, the median time to first readable text was 105 ms for a 2 MiB note and 500 ms for a 2 MiB survey with 9,344 headings.

**Release checks** used a fresh app profile on the same Mac mini. Gatekeeper accepted the downloaded app and disk image. We shared a comment, kept a note private, compared the agent’s revision and verified that a later edit cleared approval. Agent access stayed off after revocation and relaunch. All 14 sample files kept their names and contents through uninstall. A second Mac was unavailable for an independent install.

## 7. Navigate and organize your workspace

The folder tree on disk stays at the center of navigation. Start with [creating and organizing files and folders](docs/guides/organize.md) inside a library. [1.0 beta 5](docs/releases.md) includes the first group of changes below. [1.0 beta 6](docs/releases.md) adds [iCloud Drive support](docs/guides/icloud.md). [1.0 beta 7](docs/releases.md) adds [Favorites](#favorites-and-collections), faster move and rename previews and more ways for agents to find notes. The [interface and workflow findings](https://neonink.app/audit/) guide the changes to the existing reader. Side-by-side HTML comparison shipped in [1.0 beta 2](docs/releases.md).

- [x] Create a Markdown note or a subfolder at the library root or inside any writable folder. Show empty folders and open a new note ready to type.
- [x] [Create a Markdown file immediately](docs/guides/create-note.md) and save as you type in Live Preview, Source and files opened from Finder. Keep recovered drafts private until you choose to save or edit them. The [new note tests](Tests/NeonInkAppTests/NewNoteTests.swift) cover naming, keyboard navigation, Undo, conflicts and saves during a rename.
- [x] Copy, move and rename files and folders within a library. Prevent accidental overwrites. Keep drafts and review history with moved items and give copies a fresh start.
- [x] Preview affected links before moving or renaming a file or folder. Repair selected inline Markdown paths, stop on stale previews and list any unfinished repairs for manual review.
- [x] Delete files and folders with **Move to Trash**. Protect unsaved work, explain what a folder contains and support Undo. Keep removing a library separate from deleting its contents.
- [x] Open an [Obsidian vault](docs/guides/obsidian-vault.md) in place from setup, **Add Library** or the File menu. Preview the chosen folder, flag overlapping libraries and identify files waiting for iCloud.
- [x] Add a developer API in `NeonInkCore` to preview and convert [Bear backups and exports](docs/guides/import-bear.md) to Markdown with local attachments, tags and links. Leave the source untouched.
- [x] Offer **Import from Bear** during guided setup and under **Add Library**. Show the Bear destination tree and warnings before writing, open the converted folder privately and keep import records outside the library.
- [x] Open individual Markdown files from Finder without adding their parent folders as libraries.
- [x] Open a Markdown document at a specific heading from the [command line or a deep link](docs/developers/command-line.md#open-a-file-or-heading). Handle ambiguous or unavailable targets without silently opening the wrong file.
- [x] Compare two rendered versions of an HTML file side by side. Keep the source diff available and [isolate both previews](Tests/NeonInkAppTests/ReportComparisonTests.swift).
- [x] Index inline tags and the YAML `tags` and `aliases` properties in Markdown. Combine [nested tags and text search](docs/guides/tags.md) across libraries without changing file paths.
- [x] Browse nested tags across libraries or within one library. Count each file once per branch and open it in place.
- [x] Follow wiki links to notes and headings from the reader and Live Preview. Use the same targets for backlinks. Offer a choice when multiple paths match.
- [x] Use the same wiki link resolution rules in rename previews. Show changed choices and aliases, and leave wiki links for manual review.
- [x] Show embedded local images at the requested size and offer a way to open or reveal other file attachments. Keep lookups inside the library and respect exclusions.
- [x] Respect an [Obsidian vault’s line breaks](docs/guides/obsidian-vault.md) and render `<br>` as a break. Hide `%% comments %%` in Read and show edits to them in source comparisons. Preserve unfamiliar properties and plugin blocks through edits without running plugin code.

The [vault reading tests](Tests/NeonInkTests/ObsidianReadingTests.swift) cover line-break settings, comments beside code, math and links, and positions around hidden text. The full build and test suite passed on a Mac mini. In the app, we read the same synthetic notes in a vault and an ordinary folder with strict line breaks off, then turned them on in the vault. Find and search landed on the right text. After a Source edit and a pasted image, only those changes appeared in the saved file. Both comment blocks and every other byte stayed the same.

**Automated checks** cover [creation](Tests/NeonInkAppTests/LibraryCreationTests.swift), [file operations](Tests/NeonInkTests/LibraryItemOperationTests.swift), [move previews and repairs](Tests/NeonInkAppTests/LinkImpactTests.swift), [creation, navigation and read state](Tests/NeonInkAppTests/WorkspaceCreationJourneyTests.swift), [drafts, notes and reading positions](Tests/NeonInkAppTests/LibraryItemLifecycleTests.swift), [vault discovery](Tests/NeonInkAppTests/ObsidianVaultTests.swift), [Bear conversion](Tests/NeonInkTests/BearImportTests.swift), [tag queries](Tests/NeonInkTests/Search/TagSearchTests.swift), [wiki links and images](Tests/NeonInkTests/WikiTests.swift) and [search and backlinks after folder changes](Tests/NeonInkTests/LibraryOrganizationSearchTests.swift). We also tested a vault created in Obsidian 1.15.1 and two TextBundles exported by Bear 3.0.7. The original Markdown, attachments and export files stayed byte-for-byte identical.

Beta 7 checks saved files in small batches before a move or rename. In a release build on the Mac mini, one 10,000-note sample took 2.69 seconds to preview, down from 8.22 seconds on the beta 6 source. Both previews found the same 30 affected links. The [rename tests](Tests/NeonInkAppTests/LinkImpactTests.swift) cover changes between preview and confirmation. The final check still runs before any file moves.

The [import tests](Tests/NeonInkAppTests/BearConversionPlanTests.swift) cover preview, cancellation and recovery. The [tag browser](Tests/NeonInkAppTests/TagBrowserTests.swift), [standalone window](Tests/NeonInkAppTests/MarkdownWindowTests.swift), [note link](Tests/NeonInkAppTests/NoteLinkTests.swift) and [combined workflow](Tests/NeonInkAppTests/ExternalOpenTests.swift) tests cover finding the same note through different entry points. On a Mac mini we imported a synthetic Bear backup, followed its tags and links, opened all four Markdown extensions from Finder and recovered a private draft after adding the folder as a library.

### iCloud Drive

- [x] Show which libraries use iCloud Drive. List cloud-only documents by name and path without downloading them during browsing, indexing or background agent checks.
- [x] Download a cloud-only document when the reader opens it. Show progress for longer waits, let the reader retry a failed download and keep local documents usable offline.
- [x] Offer an inline download for an attachment in iCloud. Show the image or file actions when it arrives. Distinguish a pending download from a broken link or a permissions problem.

The [folder and vault tests](Tests/NeonInkAppTests/AppStoreReaderAndReviewTests.swift) open a note from Quick Open, download one image and reopen both offline without requesting other files. Tests also cover [incomplete folders](Tests/NeonInkTests/Changes/CloudLibraryTests.swift), [cancellation and retry](Tests/NeonInkAppTests/ICloudDocumentOpenTests.swift), [attachments](Tests/NeonInkTests/CloudAttachmentTests.swift), [HTML assets](Tests/NeonInkTests/HTMLInteractionPolicyTests.swift) and [agent access](Tests/NeonInkTests/ICloudLocalAccessTests.swift). The full build and test suite passed on a Mac mini. We also ran 45 file and library tests on case-sensitive APFS. In a live iCloud Drive check with a folder and an Obsidian vault, we opened one note and downloaded one image in each. Both reopened with downloads blocked. The other four files stayed in iCloud.

### Agent access to the workspace

- [x] Let agents browse nested tags, filter by tag and folder, and follow links to notes, headings and aliases in shared libraries.
- [x] Return saved document metadata and iCloud availability without downloading files. Keep favorites and private notes on this Mac.

The [MCP reference](docs/developers/tools.md) lists the current tools and arguments. The warnings-as-errors build, Swift suites and release-script tests passed on a Mac mini. [HTTP checks](Tests/NeonInkAppTests/MCPEmbeddedHTTPJourneyTests.swift) verify that starring a note leaves agent results unchanged. Tests also cover [tag counts and backlinks](Tests/NeonInkTests/MCP/Reads/MCPDiscoverySearchBacklinksTests.swift), [hidden files and metadata](Tests/NeonInkTests/MCP/MCPDocumentMetadataTests.swift), [permission changes](Tests/NeonInkTests/MCP/Server/MCPReadScopeTests.swift) and [iCloud recovery](Tests/NeonInkTests/ICloudLocalAccessTests.swift).

### Favorites and collections

- [x] Star a Markdown note or HTML file and find it in Favorites across libraries. Keep stars in local app data, private from agents.
- [x] Save a search that combines tags, text, library and reading filters as a [smart collection](docs/guides/collections.md). Update matches as notes change. Keep saved searches private on this Mac, outside the library folders.

The [collection](Tests/NeonInkAppTests/CollectionTests.swift), [saved search](Tests/NeonInkAppTests/SavedSearchTests.swift) and [keyboard shortcut](Tests/NeonInkAppTests/CollectionShortcutTests.swift) tests cover combined filters, relaunch, reconnecting a library and removal. The full build and test suite passed on a Mac mini. In the app, we saved, edited, renamed and removed collections with synthetic notes. Every note file stayed byte-for-byte identical through the shortcut checks, and removing a collection kept its notes and favorites.

The [Favorites tests](Tests/NeonInkAppTests/FavoritesTests.swift) cover private storage, drafts, library changes, renames and Trash recovery. The build passed `script/verify` on a Mac mini. We starred two notes named Aurora and an HTML file, filtered by library, removed a star while reading and reopened the app in Favorites. Every sample file kept its original bytes.

**Ready when** someone can create a subfolder and a note, copy the folder, move and rename the original with a link preview, then trash the copy and undo it. From setup or **Add Library**, they can open an Obsidian vault in place or convert a Bear backup. A Bear note with two tags appears once on disk and opens from either tag. They can follow a wiki link to a heading, see an embedded image and open an attachment. In both a regular folder and an Obsidian vault on iCloud Drive, they can open one cloud-only note, download an embedded image and view both offline without fetching unrelated files. They can open a loose Markdown file from Finder, follow a deep link to a library heading and return to the loose file with their edits intact. They can compare rendered HTML revisions and source without changing approval. These actions never grant additional agent access.

After a rename and relaunch, the same note still appears in Favorites and a saved `tag:travel` collection. Removing the travel tag takes it out of the collection and leaves the star in place. Editing a paragraph in a vault preserves nearby comments, line breaks and plugin blocks.

## 8. Research and save sources

**Complete.** [1.0 beta 8](docs/releases.md#10-beta-8) introduced Collect and research. Select a claim in a migration plan, find the original documentation and cite it without losing your place. Use **Collect** to save a useful article alongside your notes and read it offline.

### Collect a web page as Markdown

- [x] Paste a URL into Collect and extract the article directly from the original page on your Mac. Native extraction works without an account or API key.
- [x] When [Exa](https://exa.ai/) is enabled for the destination library, use it by default for eligible public URLs. Show which service will receive the URL and let the reader choose native extraction before sending it. Use **On My Mac** when Exa is unavailable or the budget runs out. Saving article text requires a separate preview directly from the site.
- [x] Preview the result, choose a folder and tags, then save a bookmark, selected excerpts or a full article where permitted. Preserve the source URL, available author and publication date, headings, links and code blocks in ordinary Markdown.

### Find evidence for a passage

- [x] Store your own Exa API key in macOS Keychain and control access per library. Connect directly from the Mac without requiring a Neon Ink account or a separate language model.
- [x] Run a semantic web search on demand from a selected passage. Let the reader review and edit the exact query before sending it. Leave surrounding text and private annotations out of the request.
- [x] Show relevant excerpts, source links, publishers and dates in a research inspector when available. Compare primary sources and opposing views, insert a Markdown citation or open a result in Collect without losing the original reading position.
- [x] Show estimated usage and let people set a monthly budget. Pause paid requests when the local estimate reaches the limit. Keep usage, caches and research history outside library folders.

**Native Collect** passed `script/verify`. The [article tests](Tests/NeonInkKitTests/NativeArticleTests.swift) cover static HTML and safe Markdown. The [Collect tests](Tests/NeonInkAppTests/CollectTests.swift) cover excerpts, bookmarks, retries, name conflicts and preserving an open draft.

**Exa previews and spending controls** passed `script/verify`. [Provider tests](Tests/NeonInkKitTests/ExaResearchTests.swift) use sample responses and a test key store. In a separate live check, the Swift client returned ten sources with excerpts for an aurora search and previewed a NASA page. Exa reported $0.007 for the search and $0.001 for the preview.

**Research Selection** passed `script/verify`. [Inspector tests](Tests/NeonInkAppTests/ResearchInspectorTests.swift) cover query edits, cancellation and placement. Use **Copy** when a passage can’t be matched safely.

**Mac walkthrough.** We saved a tagged article without a key, searched from a sample note, cited NASA and undid the edit. Removing the key switched Collect back to **On My Mac**. After [the display fixes](https://github.com/pandemicsyn/neonink/pull/130), we checked the bookmark button in the app and verified dates and excerpts in both views with sample results. [Presentation tests](Tests/NeonInkAppTests/ResearchPresentationTests.swift) and [excerpt tests](Tests/NeonInkAppTests/ResearchExcerptTests.swift) passed in `script/verify`. We waived the separate manual VoiceOver walkthrough for this milestone.

**Ready when** someone can save an article without an API key, then save a key, search from a passage and cite a primary source. Exa defaults to on for current and future libraries unless the reader turns it off for a library. That choice survives key changes. Collect offers Exa first where enabled and still saves a permitted article natively if the budget runs out. Saved notes reopen offline after the key is removed. Research stays in the app, outside MCP.

## 8.5. Working with agents

Ask Codex to tidy a folder of notes. See what changed when you’re ready. If the agent needs a second opinion on one paragraph, that request should stand out.

### Changes and optional review

- [x] Turn **Recently Changed** into **Changes**, a chronological record of edits. Group agent edits by session when a session reference is available. Show direct file edits without guessing who made them. Offer comparisons when an earlier version is available.
  - Tested with agent sessions across files, repeated identical saves, later direct edits, moves and offline libraries. **Compare with Last Read Version** appears only when that version is still available.
- [x] Send routine agent saves to Changes. By default, only an explicit review request goes to **Inbox**. Let people opt into automatic requests for each writable library. Keep preview, conflict and permission checks in both modes.
  - Tested with 100 agent saves in one session, two explicit requests, repeated saves with automatic requests on, access downgrades and storage failures.
- [x] Hide the Inbox sidebar entry when there’s nothing pending. Keep reviewed items accessible from the menu and keyboard. Preserve existing requests through upgrades and flag later edits to a requested revision.
  - Tested through launch, upgrade, pending and reviewed requests, and later edits. Inbox stays available from the menu and with ⇧⌘I.
- [x] Keep comments, comparisons and optional approval available on demand. Only a person can approve a specific revision. A later edit clears that approval. Saving, reading and clearing a request never imply approval.
  - Tested through reads, saves, cleared requests, later edits, reverts and attempts to change approval from outside the app.
- [x] Let agents [move and rename Markdown notes](docs/developers/tools.md#move-or-rename-a-note) within a shared writable library. Preview the destination and any link repairs before saving. Keep web research in the app.
  - [Move tests](Tests/NeonInkAppTests/MCPEmbeddedHTTPJourneyTests+Moves.swift) cover preserved identity and review history, drafts, exclusions, stale previews, permissions and links. [Client tests](Tests/NeonInkAppTests/MCPEmbeddedHTTPJourneyTests.swift) exercise the local command and CLI. [HTTP tests](Tests/NeonInkAppTests/MCPHTTPEndToEndTests.swift) reject research calls.

### Connect an agent

- [ ] Let people connect Claude Desktop from **Settings → Agents**. Open a desktop extension that uses the bundled helper and keeps credentials in Keychain. People can finish setup without a terminal, manual token copying or editing a configuration file.
  - [Helper tests](script/claude-desktop-qa.md) cover packaging, pairing, separate workspaces and revocation with temporary credentials. A Developer ID helper passed the earlier pairing checks. We still need to check installation, Keychain prompts, updates and revocation in Claude Desktop with a signed release.
- [ ] Simplify setup for Codex and other clients. Show what each connection can access, verify it and explain how to pause or revoke access. Keep new libraries private.
  - Automated checks cover rejected tokens, pause, revocation and token replacement. Codex lists every tool after installation and after a port change through both the app server and CLI. Claude Code 2.1.358 accepts the local setup and replacement commands. We checked the Cursor settings file and ran the Grok Bot command with a test library. The signed Codex install sheet, Cursor and Grok Bot’s **This computer** connector still need hands-on checks.

**Ready when** a cleanup across 100 notes leaves a quiet Inbox. Two explicit requests surface just those two notes. In a library with automatic requests enabled, repeated saves to one note leave one pending item. A new Claude Desktop connection sees only shared libraries, respects read-only access and stops working when revoked.

## 9. Writing and everyday editing

Stay in the editor while linking notes, adding files and working through long outlines.

- [x] Suggest notes and headings after `[[` and tags after `#`. Show folder paths for duplicate names, support keyboard selection and leave code alone. The [editor tests](Tests/NeonInkAppTests/EditorCompletionTests.swift) cover duplicate names, keyboard and mouse selection, autosave and Undo. The [Markdown tests](Tests/NeonInkTests/MarkdownCompletionTests.swift) cover code, links and existing text.
- [x] Paste images and drop images or STL files into a note. Reuse files already in the library. Copy outside files to a predictable attachment folder without overwriting existing files. Insert relative Markdown references that show images or open the [3D viewer](docs/guides/formats.md#stl-models). The [attachment tests](Tests/NeonInkAppTests/EditorAttachmentTests.swift) cover drops at the pointer in Live and Source, typing during a copy and Undo. The [file tests](Tests/NeonInkTests/AttachmentWriterTests.swift) cover reuse, name collisions and failed copies.
- [x] Fold headings and nested lists in Read and Live. Remember folds locally and reveal hidden targets when using Find, the outline or a link. Folding leaves the Markdown untouched. [Live hides up to 3,000 lines](docs/guides/reading.md#fold-a-section) at once, while Read has no limit. The [Read tests](Tests/NeonInkAppTests/ReaderFoldingTests.swift) cover navigation, reading position and printing. The [Live tests](Tests/NeonInkAppTests/LiveFoldingInteractionTests.swift) cover protected edits, Undo and changes from disk. [Editor tests](Tests/NeonInkAppTests/AppEditorControllerTests.swift) check heading links into folded vault notes and tag renames while a section is folded.
- [x] Preview the files affected by a tag rename or merge. Update inline tags and YAML tags safely, preserve code and keep saved searches useful. The [tag rename tests](Tests/NeonInkAppTests/TagRenameTests.swift) cover byte preservation, protected Markdown, conflicting edits, interrupted writes and collection retries.
- [x] Combine [unfinished tasks, dates and attachments](docs/guides/search-filters.md) with text and tags in searches and smart collections. The [search tests](Tests/NeonInkTests/Search/SearchFilterTests.swift) verified all 1,028 matches across index pages. The [collection tests](Tests/NeonInkAppTests/CollectionTests.swift) verified updates after edits, date-only changes, midnight and time zone changes.
- [ ] Suggest the next few words after a pause in typing, using OpenRouter, Claude Code or Codex. Autocomplete starts off. Setup preselects available libraries and lets you exclude any before enabling it. The [editor tests](Tests/NeonInkAppTests/EditorSuggestionTests.swift) cover accepting, Undo and layout. The [access tests](Tests/NeonInkAppTests/SuggestionAccessTests.swift) cover excluded notes and drafts. Claude Code and Codex have answered live. OpenRouter still needs a live check and a comparison of models to choose the default.

**Ready when** someone can link to the right heading in one of two notes with the same name, paste a screenshot, drop a model and follow a link into a folded section. A saved search finds unfinished tasks after a tag merge and the same attachments open from the folder in Finder.

## 10. Extended file handling

Find a passage in a scan alongside the note that references it and jump straight to the right page.

- [ ] Preview PDFs in Neon Ink with native selection, page navigation, Find and links to specific pages.
- [ ] Index embedded PDF text and use on-device text recognition for scanned pages, image attachments and pages that mix scans with selectable text. Show matching pages in library search.
- [ ] Keep the index outside library folders. Respect locked files and exclusions, refresh changed files and remove stale results. Leave cloud-only files in iCloud until opened. Keep the originals and agent permissions unchanged.

**Ready when** a search finds text in a regular PDF, a scan, a scan with a selectable footer and a screenshot. Opening a PDF match lands on the right page. Replacing or excluding a file removes its old matches without requiring a manual rebuild.

## 11. Voice dictation and editing

Speak a paragraph to add it where you started dictating, or tell an agent how to change the open note.

### Phase 1. Dictate at the cursor

- [x] Let people start and stop dictation from the Edit menu or a configurable shortcut in Live and Source. Show when the microphone is on and preview words as they arrive. Escape cancels without changing the note.
- [x] Support interchangeable transcription providers. Start with Apple Speech by default and offer Parakeet Unified English as an optional download. Show its size and progress, allow cancellation and let people remove it later. Keep models outside library folders.
- [x] Keep audio on the Mac and discard it after transcription or cancellation. Insert the final transcript at the original cursor position without requiring an AI account.

**Verified locally** with a warnings-as-errors build, the [dictation tests](Tests/NeonInkAppTests/DictationTests.swift) and synthetic speech through Apple Speech and Parakeet. The [dictation guide](docs/guides/dictate.md) covers shortcuts and model downloads. A live microphone walkthrough on a signed build is still pending.

### Phase 2. Edit the open note by voice

- [x] Offer a separate voice editing command. Let people choose a writing model independently of the transcription provider. Before sending anything to a remote model, explain that it receives the transcript, the open note and the cursor position.
- [x] Let the agent use the starting cursor position as a hint. It can format speech as Markdown or update several passages in the open note. Leave other notes untouched.
- [x] Apply the result directly with normal autosave. If the note changed while the agent worked, preserve those edits and keep the transcript available to retry.

**Verified locally** with the full test suite. The [editor tests](Tests/NeonInkAppTests/DictationTests.swift) cover automatic submission after recording, retry after a note changes, autosave and separate undo and redo for dictation and voice edits. The [voice editing guide](docs/guides/write-by-voice.md) covers setup, sharing and custom instructions.

**Still to test on a signed build** with a live microphone and writing service. Dictate a paragraph offline after setup, reconnect and ask the service to move a task to another section and mark it complete. Press **⌘Z** twice to undo the voice edit and dictation in turn, then **⇧⌘Z** twice to redo them.

### Phase 3. Take meeting notes

Start after more hands-on testing of dictation and voice editing.

- [ ] Add **Record Meeting** to the microphone menu. Explain capture permissions and remind people to get participants’ consent. Show recording status, elapsed time, Pause and Stop while they write.
- [ ] Capture the microphone and selected app or system audio separately on macOS. Handle device changes, suppress speaker echo and label local and remote turns with timestamps.
- [ ] Transcribe on this Mac in short, pause-aware chunks. Share the speech model and give interactive dictation priority. Discard audio by default.
- [ ] Save a local Markdown transcript. Offer an optional summary, decisions and action items using the meeting transcript and handwritten notes. Give meetings their own prompt and ask before sharing text with a writing service.

**Ready when** someone can take notes during a call, pause and resume, then save a transcript with both sides of the conversation without using a remote service.

## 12. Usage and Year in Review

### Local usage history

- [x] Show daily totals for writing, reading, suggestions, dictation, voice edits and research in **Settings → Usage**. Offer 7 days, 30 days and the current year.
- [x] Separate reported OpenRouter charges and estimated Exa costs from subscription request and token counts. Keep totals on this Mac, outside libraries. Let people pause tracking or clear history independently of budgets.
- [x] Batch typing counts off the save path and check editor latency with tracking on and off.

### Year in Review

- [ ] Turn saved daily totals into a private annual retrospective with writing days, streaks, busiest days, dictation time and suggestion acceptance. Handle partial years and gaps without assuming inactivity.
- [ ] Offer a shareable card with a preview and a choice of statistics. Keep sharing optional, support Reduce Motion and provide a readable text summary.

## 13. Quick Open and saved commands

Press **⌘K** to find a note, act on a passage or change how you read. Once you’ve done something worth repeating, give it a name. Try the [interactive studies](docs/design/command-palette/README.md) or follow the [milestone on GitHub](https://github.com/pandemicsyn/neonink/milestone/1).

### Find notes, actions and settings

- [x] Keep Quick Open fast and local. Put familiar files first, distinguish matching names by library and path, and show recent notes and a few useful actions at rest. Let people narrow to commands with `>` and jump to headings with `#`. Preserve scope, text search, offline states and ⌘Return for Finder.
- [x] Reveal actions for a result with the keyboard or a click. Offer a local preview, link insertion, adding a thought and catching up on a change where available. Preserve the current paragraph and unsaved work. Reading a change leaves review decisions alone.
- [x] Open a specific settings pane by name or everyday phrasing. Preview text size and theme, apply explicitly or restore the previous view with Escape. Explain why a writing tool is unavailable. Keep sharing and account changes in Settings.

### Get started with your own library

- [x] Pick a personal folder first. Offer optional writing tools, check Claude Code and Codex sign-in without sending notes and keep each choice independent.
- [x] Offer [Field Notes](docs/guides/field-notes.md) as an optional sample library alongside personal notes. Let people add it during setup or from Help and hide it without deleting saved edits.

### Ask about notes and work with selected words

- [x] Offer an optional model for **Questions and rewrites** in Writing settings. Keep Autocomplete, Write by Voice and local speech recognition independent. Show the chosen service, model, eligible libraries and usage implications before sending. Never send a search query just because someone typed it.
- [x] Ask a question with `?` or **Ask my notes**. Find passages locally, let people inspect and exclude excerpts, and show a short answer with links back to the evidence. Support follow-ups, missing evidence and copying or inserting the answer. Recheck the sources and access before each request.
- [x] Keep Ask in the reader window, open cited passages beside the conversation, return to the original note and resume a typed or dictated follow-up. Choose passages before each send.
- [x] Edit and restore [agent instructions](docs/guides/ask-agent.md#customize-agent-instructions) in Writing settings. Preview the combined instructions for Ask and Write by Voice.
- [x] Offer a separate agent conversation in Quick Open and optional agent tools for Write by Voice. Verify with synthetic providers and [local transport checks](docs/design/command-palette/provider-checks.md#explicit-agent-sessions).
- [ ] Check the signed helper and saved sign-in with live Codex and Claude Code accounts before release.
- [x] Preview an Ask answer with optional source links and an existing local photo, append it to a Markdown note in the same library and undo the addition. Save the steps for a fresh question.
- [x] Turn selected words into a checklist locally or preview a rewrite using only those words and the request. Record new dictation on this Mac, keep its words or format just the transcript. Preview the destination and the change. Let people cancel, retry or undo without losing newer edits.

### Save a command for next time

- [x] Name, find, edit, duplicate and delete a command. Let people add a shortcut, check for conflicts with existing and VoiceOver shortcuts and run the same command from ⌘K. Save the steps, instructions and destination rule on this Mac, outside libraries. Leave audio, previous inputs, answers and credentials out.
- [x] Combine a selection, current note or new dictation with a format and optional source link, date or tag. Preview the result as a note or as Markdown. Support the current note, a chosen note, a new note, an unsaved note, the clipboard or choosing each time. Check for name conflicts and recheck identities, permissions and revisions before applying.
- [x] Try **Clip to research** and **Pick up tomorrow** locally. Use **Challenge this plan**, **Check my feedback**, **Draft a bug report**, **Draft Friday’s update** and **Wrap up a meeting** to test optional model steps. Keep private annotations private. Only a person can resolve or approve. A spoken recap is separate from [recording a meeting](#phase-3-take-meeting-notes).
- [x] Save a temporary reading setup for type, size, theme and sidebar visibility. Restore the previous view in the same window when reading ends.

**Ready when** a person can find the right file among duplicates, preview a setting and cancel, ask about two chosen passages, follow a citation, then reuse a command on a different note. Verify the narrow MacBook layout, keyboard and VoiceOver paths, light and dark themes, changes on disk, revoked access, cancellation and Undo. With every service off, local commands must still work.

**Further exploration** includes resuming at the last edit, revisiting an answer when its sources change and filing a drop. The studies compare layouts and examples. They describe proposals until the corresponding checks above pass.

## Updates and What’s New in 1.0 beta 3

- [x] Randomize automatic checks between 60 and 90 minutes in signed betas.
- [x] Show version-specific highlights in Sparkle before installation. Use the same [release notes](docs/releases.md) for GitHub, the website and the app.
- [x] Show a quiet **Update available** reminder in the sidebar and menu bar. Open Sparkle on click and let it present critical updates immediately.
- [x] Open **Help → What’s New** in the Markdown reader. After an upgrade, offer a dismissible sidebar entry until the reader opens or dismisses it for that version.

**Verified locally** with `script/verify`, including signed feed tests and [update and reader tests](Tests/NeonInkAppTests/AppUpdaterTests.swift). We also [tested a live update](RELEASING.md#sparkle-updates) from signed beta 6 to beta 7. The reminders appeared in the sidebar and menu bar, and the update preserved the open note and both libraries.

## Decisions to revisit

Document pins are deferred. Starred notes are already easy to reach in Favorites across libraries. Revisit pins if people need different notes at the top of individual lists.

Native Mac tabs are deferred. Revisit restoring open documents, the active tab and reading positions together.

Keep one reader until [measurements](docs/research.md) justify another. Prototype progressive layout if opening large documents interrupts reading. Hosted sync, collaborative editing and mobile clients remain separate proposals.
