# Architecture

Neon Ink targets macOS 27.0 and opens multiple directories in place. Each directory is a library. External editors can update files at any time. Agents using MCP can work while the reader window is closed as long as Neon Ink is running and access is enabled. The files on disk remain authoritative.

## Components

| Component | Responsibility |
|---|---|
| NeonInk | Mac app with library navigation, reader, source editor and review UI |
| NeonInkKit | Workspace APIs for libraries, document reads, search, editing, review and agent submissions |
| NeonInkCore | Markdown parsing, search indexing, annotations, review state, draft recovery and atomic writes |
| NeonInkDocuments | Library records, document IDs, contained path resolution, bounded source and byte revisions |
| NeonInkRendering | Markdown rendering, live previews, Mermaid diagrams and isolated HTML previews on macOS |
| NeonInkMCP | Local Streamable HTTP server and MCP tools for agent access |
| NeonInkDesktop | Keychain storage, Claude Desktop pairing and the stdio bridge |
| NeonInkCLI | The `neonink` command bundled with the app and used by local clients |
| Local SQLite index | Disposable, rebuildable FTS5 index for titles, headings, text search, outgoing links and backlinks |
| Isolated HTML preview | Non-persistent `WKWebView` with an app-wide JavaScript setting, fail-closed remote blocking and a private `WKContentWorld` bridge for passage selection and highlights |

## Workspace state

Each feature owns its mutable state and the work that can change it. The Mac app uses main-actor Swift Observation stores. Views send actions to the store that owns the decision. When an action crosses features, `AppStore` coordinates it. For example, Quick Open validates the selection against the live catalog, then asks the workspace to open the document. Only the workspace needs to know about unsaved edits and downloads.

| Owner | Responsibility |
|---|---|
| `ReaderFindStore` | Search tasks, match selection and which scroll request Find may clear |
| `QuickOpenStore` | One sheet’s query, scope, cursor and result cache |
| `AppearanceStore` | Theme selection, preview and typography, with callbacks for saving and rendering |
| `RecentlyChangedStore` | Catalog refresh, cancellation, filtering and duplicate names |
| `ReaderHistory` | Back and forward stacks, including skipped entries and renamed destinations |
| `BannerStore` | The current message and its dismissal timer |
| `ReviewInboxController` | Inbox rows, selection, refresh ordering, filters and review confirmations |
| `ReviewInboxActions` | Review and reopen requests for the exact revision shown |
| `LibrarySnapshotCoordinator` | Per-library scan ordering, root validation, publication and downstream updates |
| `DocumentPipeline` | Loading, reloads, cancellation and successful-view receipts |
| `DocumentRendering` | Render tasks, layout reuse and matching rendered output to a document revision |
| `InboxReadState` | Read tasks and deferred receipts awaiting a matching scan |

Give new stores the values or callbacks they need. Keep the workspace reference out of the store so its transitions can be tested in isolation. Read mutable inputs at the point of use when work can be delayed. For example, Changes reads the latest catalog after a burst of changes settles.

### First run and Field Notes

Only the first interactive library choice opens writing setup. The app saves the personal folder before it checks for Codex and Claude Code. The checks request account information and available models without opening a conversation. Once both checks finish, setup suggests the first available match for each new tool in order of preference. It tries GPT-6 Luna through Codex, Sonnet through Claude Code, then DeepSeek Flash Latest through OpenRouter with a saved or entered key. OpenRouter must list the exact model in its public catalog.

**Use model** keeps a choice in memory until the user saves. Questions and rewrites and Autocomplete have separate library grants. Write by Voice works across personal libraries when invoked. Writing settings and first run share the same model and account checks. Claude Code and Codex confirm the account type again before receiving prompts or personal instructions, including on a prepared connection. These choices grant no MCP access.

First run and Help → Getting Started can add a separate, editable copy of the bundled `demo/Field Notes` files beside the workspace state. `LibraryRecord.sampleVersion` identifies the copy, even if another folder has the same name. Adding the sample leaves the current note, draft and sidebar selection in place. When the user selects Field Notes, the regular Quick Open matcher includes its notes alongside personal notes. The sample stays out of personal search, default note destinations and per-library grants.

Hiding the sample removes the registration and its local history. The files and ownership marker stay on disk. Adding Field Notes again validates the marker before reopening the same copy. If a restore changed its identity, an explicit fresh copy gets a new identifier in the workspace. The old folder stays untouched. When the bundled files change, update the allowlists in `FieldNotesSeed` and `script/release_macos.py` and run the seed and packaging tests.

## Library scans and backlinks

`LibraryChangeMonitor` watches the library root as well as its contents. Moving the folder or a parent retires the old watcher. The monitor verifies the registered directory identity before scanning and again when it attaches a watcher. If a drive disappears or a scan encounters an unreadable subtree, the monitor retains the last complete inventory. It retries with a delay that grows to 30 seconds. An inaccessible file can be checked on its own before repeating discovery. Once access returns, the scanner verifies the library with fresh hashes. A different directory at the old path goes through the app’s replacement checks.

Each library has a monitoring session and numbered updates. Each subscriber has a bounded queue and keeps the latest snapshot or status for each library that overflowed. A pending wake lets the subscriber catch up even if the folder never changes again. When the last published snapshot differs from the expected predecessor, the subscriber recomputes changes from its own inventory. This keeps a delayed rename from moving a draft or annotation that belongs to a newer file.

`LibrarySnapshotCoordinator` validates the library root before publishing a scan and checks that the registration is still current between asynchronous updates. It rechecks the selected document after refreshing review state so a late result cannot update a different note. `LibrarySnapshotQueue` processes scans in arrival order within each library. Other libraries can proceed independently. After a scan, `SnapshotReaderUpdate` decides whether the reader needs a reload. A deferred read receipt can mark only the exact revision the reader displayed. Seeing the previously rejected revision can trigger one rescan.

On launch, Neon Ink walks each connected library to find additions, removals and renames. It reuses a saved SHA-256 revision when the file identity, size, precise modification time and nonzero macOS write generation all match. The write generation catches edits that preserve both size and timestamp. New files, older baselines without this information and volumes without a reliable counter require hashing. A manual rescan also hashes every file.

For edits to known local files, Neon Ink can open just the affected notes. The scanner checks the library root, parent directories and the identity of each open file before accepting a batch. It checks the saved bytes again when the folder watcher reports the same path, so an intervening edit from another app still counts. Additions, deletions, uncertain moves and iCloud libraries require discovery. Neon Ink also scans network folders on save because another computer’s edits may go unreported. When the root is unchanged and the watcher identifies the affected paths, the scan reuses revisions for unchanged files. A root replacement or a gap in watcher history requires fresh hashes.

The monitor treats a disconnected library and an empty library differently. A remounted drive can receive a different device number. A matching volume UUID, directory identity and exclusion list let Neon Ink use the previous checkpoint to recognize moves. A cloud placeholder retains a last known revision when one is available. An offloaded file’s own identity takes precedence over the old location of its parent folder.

A verified edit at the same path can update the document row and its review state without resorting paths or rebuilding folders. A batch may include timestamp changes that affect date filters even when the text stays the same. The Inbox distinguishes a partial update from a full scan so an omitted note keeps its state.

Search tracks the last verified inventory separately from the number of successfully indexed notes. A file that cannot be decoded can therefore stay visible in the library without forcing a complete index pass on every edit. A batch that changes membership needs a matching predecessor. A rebuild, a missed update or an ambiguous move can require discovery to verify the names again.

For eligible replacements, search considers the share of the library that changed and the cost of a full sync. It targets individual rows for up to 10% of the library when a complete scan began after the last sync. A scan of specific paths verifies their revisions but inherits the previous list of names. A full sync would have to discover those names again, so the cutoff rises to 50% for these scans and for work without a reusable inventory. The [measured cutoffs](../script/README.md#choosing-between-targeted-indexing-and-a-full-sync) only guide the choice of strategy. Every batch still verifies its scope, generation and affected files. A failed transaction keeps the previous rows and their verified scope together.

Search checks each open file against the scan before reusing its indexed revision. A verified match skips reading the contents. Edits since discovery, missing index rows and outdated link excerpts trigger another read. For oversized files, the index tracks the full file revision separately from the excerpt revision.

Up to four workers prepare documents in bounded batches. A single writer updates SQLite in one transaction, so a cancelled or failed import leaves the previous index intact. Simple relative links can use the scanned file list directly. Encoded, ambiguous or missing destinations go through the full link resolver. Opening **Backlinks** queries the saved links for the selected document. When a target appears or disappears, Neon Ink can resolve its saved links again without rereading the referring notes.

When indexing takes longer than half a second, the library’s sidebar row shows progress. **Search text** and **Backlinks** show how many documents have been processed when the library is in scope. The count includes files that were already up to date. Results refresh after the transaction commits.

Smart collections ask the index for matching document IDs. They skip ranking, snippets and pagination, apply current library exclusions and availability, then check private filters such as unread status. Changing a read receipt can reuse the same search matches. Interactive search still ranks results and supplies snippets. An approved replacement folder contributes indexed matches and counts only after its own index commits. The workspace records this requirement across launches. Collections that depend only on reading state can use the verified catalog immediately.

Quick Open keeps the latest results while the sheet is open. The cache key includes the query, scope, current library and document catalog revision. It also includes the IDs and names of connected libraries in sidebar order. Moving the highlight reuses the results. Return checks that the highlighted file still appears in the current results before opening it.

## Tag renames

`TagRenamePreview` scans one pinned library with iCloud materialization disabled. It keeps revisions, file identities and short excerpts. In a vault, it also marks edits that fall inside the comment ranges Read removes. This never changes which bytes are written. `TagRename` checks Yams scalar marks against the original UTF-8 bytes. A disposable Markdown parse labels literal candidates so repeated prose tags can be distinguished from identical text in code and links without relying on parser columns. The original and marked occurrence sequences must agree. After splicing only verified ranges, it checks the resulting tags, aliases and ordered inline occurrences again.

The coordinator shares link repair’s editor checks, monitor barrier and open-note receipt. It rejects a stale preview before the first write. Each note then goes through `HumanMarkdownSaveService` with its expected revision and fresh registration, identity and draft checks. Once a save succeeds, later failures are reported per note. A retry considers only unfinished paths. Rolling back could overwrite newer edits, so there’s no automatic undo.

The preview snapshots each affected collection’s query and scope. It rewrites only tag tokens and flags newly contradictory filters, including excluded ancestors. All-library queries require a single connected library and complete coverage. Retries retain earlier skips and restrict writes to unfinished paths. After every planned note succeeds, the main actor checks live scopes and exact query bytes and calls `updateSavedSearchQueries` without suspending. The batch persists before publication and refreshes the active collection. A conflict or persistence failure leaves saved notes intact and allows a collection-only retry.

## Opening and refreshing documents

The Mac app authorizes the library root and passes its record and document ID to `WorkspaceDocument.read`. On refresh it also supplies the previous revision, source and any comparison after reconciling renames. Kit checks library membership, calls Core’s `DocumentLoader` once off the main actor and reads the existing review store without advancing read state. Core calls NeonInkDocuments, which resolves the path and binds the revision to the same file bytes used for parsing or bounded source fallback. Kit keeps no second document cache.

AppStore checks the load token, current selection and root again before publishing a result. It coordinates navigation, anchor remapping, rendering, editor reconciliation and successful-view receipts. History advances only once the destination is available. Cancellation discards obsolete results but cannot interrupt a synchronous Core read already in progress.

The standalone NeonInkDocuments library uses Foundation and CryptoKit. Call `DocumentSource.load(documentID:in:)` off the main thread with an already authorized library. It checks ownership and resolves a regular file inside the canonical root. It retains up to 2 MiB for normal reads or a 64 KiB source excerpt on fallback. Hashing still reads the entire file. Path checks precede opening the file and do not guard against concurrent path replacement.

NeonInkKit, NeonInkCore and NeonInkDocuments compiled for iOS devices and simulators in a one-time check with a minimum deployment target of iOS 18.4. The check did not build an iOS app or test runtime behavior.

## Fold model

`MarkdownFolds.parse` walks cmark blocks off the main actor, with a separate heading stack per container. Pass the entire source and the loaded dialect. The adapter parses the projected text before any reader-only line breaks are inserted. The returned label and body spans are half-open original UTF-8 and UTF-16 ranges. A list item with a nested list keeps its first block visible. The remaining paragraphs, lists and code form one body so closing the item keeps its supporting material together.

When a list marker and heading share the same label and body, the heading owns the single region. Body fingerprints combine disjoint source segments and child digests, so each level can reuse the work below it. A corrupt fold entry is discarded independently, and an unfamiliar cache format leaves the workspace intact.

The closed set is independent of the merged hidden spans. A disk parse prunes saved IDs that no longer match. While editing, the parser intersects the wanted IDs with the current regions in memory. An incomplete fence or an oversized draft can temporarily remove matches. Undo restores them. Explicit fold actions update the wanted IDs immediately. Each ID fingerprints the ancestor labels, label, kind and body. Indistinguishable copies also require the same visible revision and position. Library records hold up to 256 IDs per note for the 128 most recently updated notes. `AppStore.folds` and `MarkdownWindow.folds` each own a `MarkdownFoldState`. Standalone windows keep the closed set in memory. Editor changes invalidate ranges immediately and debounce parsing. Read switches back to disk offsets as soon as editing ends, even if closing the session is still pending. Only buffer changes for the active editor and loaded note can refresh normalized editor offsets. Fingerprints normalize line endings and omit the BOM so switching modes preserves the closed set.

Read keeps the complete render for Find, review, navigation and reading positions. Top-level sections use rendered block bounds. Inside lists and quotes, temporary markers locate boundaries after MarkdownKit layout and are removed before styling. Image substitutions adjust the offsets. If the ordered kinds or counts differ from the source model, Read offers no controls. `ReaderProjection` removes closed bodies from a display copy and maps UTF-16 offsets at the text view boundary. A selection spanning a join can be copied but cannot anchor a passage. Jumps reveal intersecting bodies before placement.

Live keeps the full LF-normalized source in native TextKit 2 storage. While sections are closed, `LiveFoldFilter` forwards visible paragraphs to `MarkdownLivePreview` and skips hidden paragraphs during enumeration. Subclassing the storage and overriding enumeration broke height estimates and pointer drops when the vertical scroller appeared. Invalidate layout at both visible edges of each changed span. The filter shifts bodies during storage editing, including marked text. The initial parse and full replacements such as disk reloads start immediately. Once typing starts, only visible disclosure controls and closed bodies follow edits during the debounce. A later parse may retain only exact matches at the shifted offsets. It cannot extend a fold into newly covered text.

AppKit can send a group of changes directly to the plural edit callback. Check all destructive ranges before insertions and reject the whole group when it would remove hidden text. Session replacements reveal their affected ranges before entering the edit pipeline. A full reload detaches the filter without changing saved choices and restores matching folds from the next parse.

The worst typing cost comes from a long hidden run beside the caret. Live counts the union of hidden paragraphs on entry and on explicit closure, with a budget of 3,000. Fold All checks the complete set before moving the selection or changing any folds. Previously saved choices over the limit stay available in Read. Declining a new fold leaves the saved choices unchanged. The accessibility projection maps visible UTF-16 positions back to the source. At a join, a selection starts after hidden text and ends before it. Source and unfolded notes use the normal AppKit delegate.

## Find in the Markdown reader

Find searches the visible source or the current formatted text using nonoverlapping UTF-16 ranges. At 64 KiB of UTF-8 text, the scan moves off the main actor. Cancellation takes effect between Foundation searches and again before publishing results. Navigation commands received during the scan wrap against the final count. A newer scroll request takes precedence over the automatic jump.

The result revision and active index change independently. TextKit paints Find above passage backgrounds. Moving between results replaces only the old and new background colors, preserving passage underlines. Changes to content, palette, passages or results rebuild the temporary attributes. Width and theme changes can reuse results when the rendered bytes are identical.

## Mermaid diagrams

The Markdown renderer keeps the source in the selectable text and reserves space with an attachment. The reader schedules visible diagrams first, then nearby diagrams. As images arrive it adjusts the reserved height and compensates for layout changes above the viewport. The text offsets used by Find, selection and passage highlights stay stable.

`MermaidSnapshotService` coalesces matching requests. A dedicated, non-persistent WebKit view loads Mermaid from the bundled MarkdownKit resources with remote access blocked. The renderer uses strict mode and a time limit. Invalid or oversized diagrams fall back to their source. A new document, width or theme invalidates obsolete work.

Cache keys include the source, renderer version, theme, scale and width. The memory cache holds up to 64 entries or 48 MiB. The local disk cache holds up to 256 entries or 64 MiB, verifies images on read and evicts older entries.

## STL previews

The reader opens one local model at a time in a sheet. A standalone file or a library-relative link goes through `STLMeshLoader` and a bounded binary or ASCII decoder off the main actor. Metal renders the thumbnail in memory and draws the interactive view on demand. No model, cache or thumbnail is written into a library.

The active sheet watches the verified file and its parent directory. Its two vnode subscriptions cover individual models outside the Markdown and HTML index, including standalone files with no library monitor. Replacements are checked against the current library before display. Moves above the watched parent and changes made from another machine on a network volume may not deliver events.

## Local data and permissions

Neon Ink reads documents from their original folders. It stores workspace files in `~/Library/Application Support/NeonInk/Workspace-v3/`, outside your libraries. You can open the same notes in another installation without copying the workspace.

| Path | Contents and storage guarantees |
|---|---|
| `state.json` | Registered libraries, folder references, root directory identities (`LibraryRootIdentity` pairing `(st_dev, st_ino)` with persistent volume UUID when available), display names, sidebar order, exclusions, theme preferences, navigation, favorites and saved collection definitions |
| `checkpoints.sqlite` | Last verified inventory by library and path, including file identity, revision, precise timestamps, write counters and cloud availability. A missing or mismatched checkpoint requires fresh verification. |
| `usage.sqlite` | Local daily totals by metric and service or model. No document identifiers, prompts or text. An empty `usage.sqlite.disabled` file pauses tracking independently of the Exa budget. |
| `positions.sqlite` | The reading position for each note. A position change writes only the affected anchor. |
| `search.sqlite` | Disposable SQLite FTS5 index for search and backlinks. Schema 8 stores file modification times, the first unfinished task and local attachment presence. NULL means unknown, so incomplete parses match neither polarity of a content filter. Neon Ink rebuilds damaged, incompatible or incomplete indexes from local files in connected libraries. Offline libraries return to search after they reconnect and sync. Cloud-only files stay in iCloud. A temporary `search.sqlite.rebuilding` marker keeps incomplete results hidden if the app quits during recovery. |
| `Caches/Mermaid/` | Owner-only diagram snapshots. Unreadable entries are cache misses and can be rendered again. |
| `Review/` | Inbox records, read receipts, history, pending moves and retention counts in `review.sqlite`. Last-read source snapshots stay in separate files under `retained/` with size and age limits. |
| `MCP/` | The grant store requests `0o700` when creating the directory for `access.json`. The review queue (`ReviewQueue/`) and write locks (`locks/`) use default directory permissions. These stores request `0o600` for new files and leave existing directory modes unchanged. |
| `Annotations/Private/notes.json` | Human-only private notes and highlight marks (`PrivateNoteStore`) using a private lock file, `0o700` directories, `0o600` files, `O_NOFOLLOW` and atomic replacement with `F_FULLFSYNC` and a fallback to `fsync` |
| `Annotations/Shared/threads.json` | Explicitly shared review comment threads (`SharedCommentStore`) physically separated from private notes with the same lock, permission, `O_NOFOLLOW` and atomic replacement guarantees |
| `RevisionReview/` | Pinned review baseline metadata and human-only approval records (`state.json`) plus bounded SHA-256-verified canonical UUID `.utf8` baseline snapshots (`snapshots/`) stored by `RevisionReviewStorageEngine` with pinned directory descriptors (`O_DIRECTORY`, `O_NOFOLLOW`), `0o700` directories, `0o600` regular files, bounded reads (32 MiB cap), `fsync`-backed atomic replacement (no-clobber `RENAME_EXCL` for snapshots) and orphan snapshot pruning |
| `Drafts/` | Per-document recoverable Markdown drafts (`EditorDraftStore`) using a `0o700` directory, `0o600` files, `O_NOFOLLOW`, `fsync`-backed atomic replacement and monotonic version gating |

A move can update several stores. The registry saves the paths that have already moved along with favorites and navigation. If the app closes before the scan checkpoint commits, the next scan uses that record to avoid repeating a swap. The Inbox tracks a separate operation until the stores for drafts, annotations, approvals and reading positions have each acknowledged it.

Before publishing a move to the Inbox, the registry saves the same operation ID used for reading positions. If the Inbox cannot commit, the registry temporarily records observed revisions and path changes for that directory. This lets a later scan distinguish an edit followed by a revert from an unchanged document. Recovery applies the changes in order. Paths involved in an unfinished move stay protected if a later scan reuses a filename. The Inbox and the private approval store reconcile revision numbers before accepting more incremental changes. Replacing the directory discards the old handoff.

Launch validates the whole workspace before restoring it. A missing registry starts a new workspace only when no durable library data remains. If the registry is missing alongside existing records, unreadable, unsupported or contains duplicate library IDs, Neon Ink leaves it untouched through quit. Quit the app before restoring a consistent backup of the workspace. Keep the database files and their companion files together.

Library removal commits the removed ID in `pendingLibraryRemovals` alongside the updated library list. Launch retries unfinished cleanup only for those IDs and clears each marker after the durable stores succeed. An empty or incomplete list alone never authorizes deleting local work.

Mac app access stays independent of [agent connections](#agent-connections) and library grants. Local reading, annotation, baseline comparison, human approval and Markdown editing operate on private libraries with no MCP grant. Removing a library leaves the source folder intact, revokes any MCP grant and permanently clears its local records, drafts, private notes, shared comments, baselines, revision approvals, queued submissions and index rows.

## Writing suggestions

`EditorSuggestionController` asks for text one second after the last edit and draws the answer over the editor. It sits beside `EditorCompletionController`, whose list of notes, headings and tags always gets Tab and Escape first. The suggestion never enters text storage. `SuggestionSpace` adds display-only spacing below the current paragraph so wrapped lines don’t cover the note. `MarkdownLivePreview` applies it in Live, including while `LiveFoldFilter` is installed. Source has no paragraph delegate, so `SuggestionSpace` becomes one while it needs room. TextKit ignores spacing after the last paragraph, so the text view gets a temporary minimum height there.

`SuggestionService` in NeonInkKit stores separate provider and model choices for Autocomplete, Write by Voice and the optional utility model, plus Autocomplete and utility library grants, in `suggestions.json` beside the app state. Existing voice permissions retain their original recipient when Autocomplete changes. The three features share one OpenRouter key in Keychain. A library’s permission is tied to its folder identity. The service checks permission when a request starts and again just before sending, because loading a key or starting a helper takes time. Changing any setting cancels requests already under way. A problem pauses requests for 30 seconds to five minutes and appears in Settings.

Each service implements `SuggestionProvider` and returns the model’s raw reply. `SuggestionText.clean` accepts only text inside the requested tags, removes words that repeat the surrounding text and restores a missing space. The Claude Code provider starts one process per answer and keeps another ready while you type. The Codex provider keeps one `app-server` per active model running with a new unsaved thread for each answer. A running server can remember a previous sign-in. Before sending text, Neon Ink compares its account with a fresh `account/read` from a short-lived process. That process receives no writing and opens no thread. Neon Ink compares the account type and any available user ID, email, plan and workspace name in memory. It discards those values after the check. Both send note text through standard input, never in arguments, and stop after two idle minutes. Codex merges an empty server list with the reader’s own settings, so its MCP servers have to be turned off by name. The provider accepts only a ChatGPT sign-in and OpenAI’s own model provider, because Settings says where the text goes and what pays for it.

### Quick Open questions and writing commands

The utility model starts off. Its service, model and library grants are independent of Autocomplete and Write by Voice. Changing the recipient requires its own grants. A command captures the recipient and checks it again before sending. Utility calls use separate request limits and deadlines of 150 seconds for questions and 300 seconds for formatting.

`AskSession` starts a read-only Claude Code or Codex conversation on explicit send. It intersects active MCP grants with Writing grants and passes the resulting library names and IDs to the agent. The stdio bridge limits tool discovery and requires an allowed tool and an explicit in-scope library ID on every call. The agent returns numbered citations with paths and quotes. Neon Ink checks the quotes against saved Markdown before creating source links. Follow-ups reuse the provider process until cancellation, expiry or an access change.

For OpenRouter, Ask uses the portable NoteAgent package with the libraries enabled in Writing. The Mac host checks grants and folder identity at each step. It verifies index hits against saved Markdown and checks quotes before showing links. Voice can use the same read-only tools in the active library when Questions and Rewrites has an OpenRouter grant there. Voice edits still go through the editor’s snapshot and undo checks. A conversation permits eight model requests and sixteen tool calls per turn. The host meters the whole turn and adds the costs of individual requests.

In the explicit manual mode, `AskSession` finds candidates locally. It reads bounded passages from saved files in allowed libraries, skips cloud placeholders and checks file identity and content again before use. Only the reviewed excerpts, question and any explicit follow-up context go to the service. Citation numbers refer to that request’s ordered sources.

`QuickOpenMaterial` captures one invocation. A rewrite sends the chosen words and instructions. A voice memo sends only its transcript and instructions. Neither path sends the destination note. A checklist needs no service. The user checks the result and destination before anything changes. Editor changes use the existing undo manager and autosave, and new notes use exclusive creation.

### Saved commands

`SavedCommandStore` keeps named commands in app support, outside the library folders. A command describes one input, a format, optional additions and a destination. Its instructions and optional shortcut belong to the definition. The current selection, transcript, answer and model credentials stay out of that file. A shortcut and a search result enter the same preview flow.

Each run captures fresh input. Local formats avoid a service call. Model formats reuse the utility model’s recipient, library and revision checks. A feedback run uses an open shared comment and the matching passages from the review baseline and current note. It cannot post a reply, resolve a thread or approve a revision.

A chosen destination records the library, its root identity, a relative path and a file identity. An atomic save can replace the underlying file. After an editor save, a verified write receipt lets Neon Ink update matching destinations. For agent edits, tag renames and link repairs, the next library scan must confirm a chain of replacements at the same path. A replacement from another app needs a fresh choice. Preview and apply still check for intervening changes.

A reading session borrows the main window’s appearance and column layout. Settings and separate Markdown windows keep the usual preferences. Ending the session restores the prior view. Opening another note or closing the window also ends the session.

## Collect and web research

NeonInkKit handles [native article extraction](native-collection.md) and Exa requests. **On My Mac** fetches a public page directly. An Exa preview stays in memory. To save article text or an excerpt, Collect fetches the original page on your Mac after you choose a native preview.

The app stores the Exa key in Keychain separately from the MCP token. Library permissions and estimated spending live outside the library folders. Reader searches and previews share a monthly limit. The service reserves the estimated cost before dispatch. A failed request can still count toward the limit.

The MCP server has no research provider or research tools. An agent can use its own sources and propose a cited revision through the regular write tools.

## Server lifecycle

The app owns one MCP server across all reader windows. The server is off by default. Closing the last window never quits the app, so an enabled server keeps running and stays available in the menu bar. Pause, token changes and Quit close open HTTP and subscription streams. Launch at login is a separate choice for an installed app.

SwiftNIO listens only on IPv4 loopback. Requests pass through host, origin and bearer-token checks before the [Swift MCP SDK](https://github.com/modelcontextprotocol/swift-sdk) handles the stateless `2026-07-28` protocol. Each POST supplies its own protocol metadata. A `subscriptions/listen` POST can stay open to receive server-sent events about changes to `neonink://libraries`. Grant changes affect the next read. Only shared catalog changes wake subscribers. Shared comment activity and revision approvals emit no subscription events.

A pending write rechecks endpoint lifetime when taking the document lock and again before the atomic rename. The review queue rechecks endpoint lifetime and current grants after acquiring its lock. Shared comment reads and agent replies recheck endpoint lifetime, grants, root filesystem identity, exclusions and canonical on-disk paths before querying or committing.

The app and MCP tools use the same grant store, write locks, review queue and shared comment store. MCP reads use the live filesystem within each authorized root. The reader maintains its separate rebuildable search index. A review request wakes the app in process and persists outside the library so an interrupted scan can resume on relaunch. See the [setup and transport guide](mcp.md).

### Agent connections

All note and review tools run in Neon Ink. The app binds to `127.0.0.1` on the selected port, normally 7483. The address stays on loopback even if the port changes. A cloud connector can’t call it directly. The local command needs the app and server running too. Help and `neonink skill` work offline.

| How the client connects | What runs on the Mac | How it authenticates |
| --- | --- | --- |
| Codex plugin | Codex launches the plugin’s copy of `neonink mcp`. The app and CLI can share a Codex profile. | Saved helper sign-in for the port |
| Claude Code, Cursor, Grok Bot and other local commands | The client launches `neonink mcp` from the Mac app. Grok Bot calls this a custom connector on **This computer**. | Same helper sign-in |
| Terminal | `neonink` sends a request directly to the local server. Installing the optional link only puts the command on the shell’s path. | Same helper sign-in or an explicit token |
| Claude Desktop extension | Claude launches its own copy of `neonink desktop-stdio`. | Separate pairing for this workspace |
| Direct HTTP | The client calls `/mcp` itself. | General token in the `Authorization` header |

Both stdio entry points use `DesktopBridge`. It accepts clients that start with `initialize`, answers `ping` locally and forwards `server/discover`, `tools/list` and `tools/call` over authenticated HTTP. The tool catalog and library checks are the same on both paths. The bridge doesn’t forward subscriptions. A successful handshake alone can’t confirm access. Check with `list_libraries`.

#### What the token protects

Loopback keeps other computers out. It still lets local processes send requests. A process that only knows the URL can’t read notes through the server. Each request needs a valid bearer token. The server then checks the requested operation against the library’s grant and exclusions.

A program running as the user can invoke a signed-in helper and use those same grants without seeing the token. That’s the trade-off behind setup with a single prompt or command. The helper authenticates its request to Neon Ink. It doesn’t authenticate the program that launched it. A program with independent filesystem access can also bypass the Neon Ink tools entirely.

**Activity** uses the name in `io.modelcontextprotocol/clientInfo`. For a local command the bridge falls back to the name from `initialize`, then to “MCP client”. The extension reports “Claude Desktop” and the CLI reports “neonink-cli”. These names help diagnose connections. They can’t prove which app made a request or support per-app permissions. Clients of the same workspace share its general token, apart from the paired extension. Revoking just one of those installs would require separately issued credentials and a way to revoke each one.

The server uses a local bearer token. It doesn’t implement [MCP’s optional OAuth flow](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization). OAuth would require an authorization server, client authorization and a token lifecycle. It could support separate grants. Clients would still need to protect the credentials they receive.

#### Where sign-ins live

[Keychain](https://developer.apple.com/documentation/security/keychain-services) lets the app and helper reconnect across launches without storing credentials in a library, the workspace state file or an installation prompt. The app and helper each own their Keychain items. macOS uses [code signing requirements](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/AboutCS/AboutCS.html) to recognize the owner across updates. A locked keychain, a one-time approval or a change in signing identity can lead to another prompt. If Keychain is unavailable, the installed app has no plaintext fallback.

- **Server.** `KeychainMCPTokenStore` stores the general token under `com.neonink.mcp.http.bearer-token` with an account derived from the canonical state path. `AgentServerModel` loads it when starting the listener. The listener checks requests in memory. Explicit sign-in and private copy actions can read Keychain again.
- **Local commands.** After checking the helper’s signature and the running process’s audit token, the app passes the credential over standard input to `neonink auth login`. The helper verifies it with `list_libraries` before saving it under `app.neonink.NeonInk.cli` for `127.0.0.1:<port>`. The bridge looks it up for each forwarded request so a new login or logout takes effect without a restart. An explicit `NEON_INK_MCP_TOKEN` takes precedence.
- **Manual configuration.** **Copy Configuration** in **Manual Setup** or **HTTP Setup** inserts the actual token into the helper environment or HTTP header. The preview uses a fixed mask. The clipboard item is marked concealed and local to this Mac. Neon Ink clears it after a minute if the clipboard hasn’t changed. Pasted settings and clipboard history can retain a copy.
- **Claude Desktop.** The app and the extension helper keep separate Keychain copies of a pairing secret. The app publishes only the listener port and a fresh nonce in `desktop-endpoint.json`. Both sides derive a bearer token for that listener from the secret, port and nonce. The pairing survives a port change or general token replacement. **Disconnect** removes this pairing. [Revoking all access](guides/agent-connection.md#control-or-stop-access) also invalidates the general token.

Local command sign-in runs separately from server changes. Closing setup, pausing, changing the port, replacing or revoking the token, or quitting cancels a pending sign-in. Neon Ink stops the helper if it waits more than a minute for Keychain. A sign-in that already finished stays in Keychain until you replace it or run `neonink auth logout`.

#### What the installers receive

`CodexPlugin` prepares a [local plugin](https://developers.openai.com/plugins/build/plugins) under `~/Library/Application Support/NeonInk/Codex`. **Open in Codex**, **Copy Prompt** and the Terminal command all point to that marketplace. Codex installs the plugin. Neon Ink leaves existing Codex settings alone. The plugin contains a verified helper and the selected port. Repeat setup if the port changes.

`ClaudeDesktop` builds a [custom extension](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_398d7e5a26) with a manifest, an icon and a verified helper. The default workspace needs no configuration. For another workspace, `NEON_INK_DESKTOP_WORKSPACE` supplies an opaque identifier so the helper can find the matching endpoint and Keychain account without exposing the workspace path. Neither package contains notes or credentials.

Apple code signing identifies the executable. Anthropic reviews extensions in its directory separately. Neon Ink generates the `.mcpb` locally without a separate archive signature. Claude can display a developer verification warning even when the bundled helper passes Neon Ink’s signature checks. See [what Claude’s warning means](agents/claude-desktop.md#why-does-claude-show-a-warning).

After installation, Claude groups tools using the [annotations](https://modelcontextprotocol.io/specification/2026-07-28/schema#toolannotations) in `tools/list`. `MCPToolCatalog` marks ten tools with `readOnlyHint`. Writing documents, requesting review, replying to comments and running web research all have side effects. The [extension manifest](https://github.com/modelcontextprotocol/mcpb/blob/main/MANIFEST.md#tools-and-prompts) has no setting to preapprove tools. Claude controls [when it asks for permission](agents/claude-desktop.md#why-does-claude-ask-before-reading-a-note). Neon Ink enforces library grants on every tool call.

## Library boundaries

**Add Library** registers a directory and its descendants. A project is an ordinary library. **All Libraries** combines results and has no directory of its own. Creating a note from that view requires a destination library.

- Persist a stable library ID, folder reference, display name, sidebar order, exclusions and last reading location outside the source tree. Renaming a sidebar entry changes only its label.
- Scan recursively for supported documents. Skip version control internals, dependency trees and build output by default. Let people adjust exclusions per library. Establish a baseline on first scan so existing notes do not flood change tracking, keep ordinary filesystem edits out of your **Inbox**, and surface recent file updates from any source in **Changes**.
- Apply snapshots in arrival order within each library. `LibrarySnapshotProjection` sorts the catalog once off the main actor and uses it to prepare review rows. Cloud-only and temporarily unreadable files still count toward folder totals, but only readable files supply review revisions. Content edits refresh metadata while reusing the folder tree when the visible folders and document directories match. The app checks the monitoring generation and library root before publishing the result.
- Scope document paths, index queries and watch events by library ID. Show the library and relative path in search results. Resolve relative links from the containing document.
- Detect duplicate and overlapping folders by canonical path and filesystem identity, explaining the overlap and navigating to the existing library to prevent double indexing.
- If a folder moves or becomes unavailable, retain its registration and offer **Reconnect Folder…** (or **Reconnect** when offline). Reconnecting revokes any active MCP grant. `LibraryRootIdentity` matches directories by inode (`st_ino`) and persistent volume UUID when both identities include one (falling back to `(st_dev, st_ino)`), with file-ID bookmark resolution for legacy records without a persisted identity. Reconnects, automatic snapshots, MCP grants and document loads share the same root checks. If there is local review or editing work or the stores cannot be verified, Neon Ink requires the original directory. Add a different folder as its own library. Human reads, saves and review verification also check the pinned directory descriptor (`PinnedRootIdentityGuard`).
- When a library without local work is replaced, Neon Ink records the pending review reset alongside the new identity. It clears old queued requests and Inbox history before using the replacement. A relaunch resumes an interrupted reset.
- Removing a library through **Remove from Neon Ink…** asks for confirmation and blocks removal while the library has active, saving or pending editor changes (`libraryRemovalBlocker`). Once confirmed, Neon Ink stops watching the folder, revokes any MCP grant and permanently clears its local drafts, private notes, shared comments, review baselines, revision approvals, queued submissions and search index rows. Source folders and files on disk remain intact during library management.
- Keep Mac app access independent of MCP grants. Only explicitly shared libraries are visible to an agent. Enforce scope for search, backlinks, shared comments, assets and resolved paths as well as writes. A link in a shared document grants no access to another library.

## Opening and reading a document

1. Resolve the document within an authorized root. Inspect file size before allocating a full buffer and enforce the 2 MiB decoded UTF-8 byte budget before handing text to MarkdownKit.
2. Render Markdown with selectable MarkdownKit under that explicit 2 MiB parser budget. For oversized input or failed rendering, explain the issue and offer a bounded source preview with access to the original file. Never save a partial preview over a document.
3. Restore the last heading and nearby text anchor. Use the heading path and surrounding text to recover after edits above the viewport.
4. Reuse prepared content by revision, width, typography and appearance. Cancel obsolete work when switching documents.

## Appearance

One app-level theme store manages [appearance settings](themes.md). The active light or dark selection resolves into named colors shared by SwiftUI, AppKit, MarkdownKit and the source editor. Preview cards and documents use the same resolver. Preferences and imported themes live outside user libraries.

Layout metrics stay separate from palette values. Color changes reuse parsed content, refresh styled text and key color-dependent caches by resolved colors. Typography changes remeasure and restore the reading anchor.

## Annotations, anchoring and shared feedback

Private notes, highlight-only marks and shared comment threads attach to rendered Markdown, Markdown source and HTML visible text through immutable W3C-style `TextQuoteAnchor` records. Each anchor stores the selected quote, prefix and suffix context (64 UTF-16 code units per side by default, expanding to 512 to disambiguate repeated passages), the anchored revision, the surface kind and the exact UTF-16 range.

`AnchorResolver` verifies exact same-revision ranges directly and resolves anchors across revisions with bounded linear-time Knuth-Morris-Pratt search across exact full context, whitespace-normalized full context, single-side context and bare quotes. A document batch shares the UTF-16 text and its normalized form. Short quotes with fewer than 24 normalized UTF-16 code units require some of their original context to survive when they had context at capture. The inspector flags missing and ambiguous passages for manual reattachment.

Within-library document renames, including chains and swaps, migrate private notes, shared comment threads, review baselines and recoverable drafts across the local stores. The Inbox saves a pending operation with its updated library state. Each store records the operation ID so a later scan can finish an interrupted move without reversing a swap. Drafts carry a receipt through the existing cycle journal and the gap between copying and removing a draft. A separate completion record survives later edits and discards. If a store is unavailable, the Inbox keeps tracking changes and queues later updates in order.

When a document disappears, Neon Ink keeps the draft and archives annotations against its last revision. A matching nonempty revision at the original path can restore private notes. Archived shared threads stay hidden until a reviewer confirms restoration. The store checks the live file under the write lock before sharing the threads again. File deletion invalidates approval and clears the pinned baseline.

Private notes, shared comment threads and local drafts stay in separate stores. `MCPFeedbackService` queries `SharedCommentStore` exclusively and returns an explicit wire allow-list containing thread IDs, bounded quotes, anchored revisions, resolution state and bounded messages. Private notes, drafts, implicit anchor prefix and suffix context, UTF-16 ranges and approval state remain inaccessible over MCP even with read/write library access.

Authorized agents read shared threads with `get_comments` under read-only or read/write grants and append agent replies with `reply_to_comment` under a read/write grant and matching `expected_revision`. Inside the comment store write lock immediately before atomic persistence, Neon Ink rechecks endpoint lifetime, write grant, root identity, exclusions, canonical path and live file revision. Starting threads, editing private notes, resolving or reopening threads and approving revisions remain human actions.

## Review baselines and human approval

The app opens `RevisionReviewStore` asynchronously and reads snapshot text on demand. It retains up to 1,000 deleted-document records for up to 30 days to reject stale operations. This limit applies to revision metadata, separate from archived notes and threads.

`RevisionReviewStore` pins one review baseline per document when review begins or when the reviewer leaves a comment, keeping that original version under review across later revisions until explicitly advanced or cleared. Baseline snapshots live outside user libraries, pass SHA-256 verification on read and obey bounded retention limits (default 512 KiB per document, 32 MiB total and 500 snapshots across libraries) with oldest-first eviction and explicit unavailable reasons when a snapshot exceeds limits, is evicted, expires or fails verification. `DocumentDiffEngine` compares the current Markdown or HTML source against the pinned baseline separately from last-read change tracking in `ReviewInboxStore`.

Human approval binds a human-only `RevisionApprovalRecord` to the exact `DocumentRevisionAuthority` pairing the file’s SHA-256 content revision with its monotonic `revisionGeneration`. Opening a document (read state), marking an **Inbox** submission reviewed, resolving a shared thread and approving a revision stay four separate decisions.

Any subsequent observed content change advances `revisionGeneration` and invalidates prior approval, including reverting file bytes back to a previously approved revision. Fresh human approval is required after every change, and resolved threads stay resolved. MCP tools expose no approval action, and replacements never inherit prior review or approval.

## Editing, conflict resolution and agent writes

The workspace opens eligible Markdown in **Live** after checking for recovery drafts. Inbox reviews, targeted heading links, search passages and recovery prompts open in **Read**. The normal document loader and reader remain responsible for saved revisions, search destinations and review. An explicit return to Read survives reloading the same document.

**Live** and **Source** share a text view and an undo manager. `MarkdownLivePreview` supplies display-only TextKit 2 paragraphs with the same UTF-16 length as the source. Live parses candidate lines with swift-markdown and caches the resulting ranges for formatting and link navigation. Moving the caret invalidates the paragraphs it leaves and enters. Find reveals the match while the search field has focus. The task shortcut, accessibility action and click all replace only the bracket contents as an undoable text edit. Conflict comparison always uses plain Markdown.

`EditorAttachmentController` reads Finder file URLs or PNG, TIFF, JPEG and HEIC data from the pasteboard. It leaves plain text to the editor. A temporary text storage observer tracks the UTF-16 insertion range while `AttachmentWriter` works off the main actor. An overlapping edit, a new editor session, a rename or a conflict prevents the insertion. The writer returns the paths of published copies so the editor can report them. A successful batch uses one `applyUndoableEdit`. Undo and redo affect only the Markdown.

The writer reuses authorized library assets through `WikiLibrary` without requesting downloads. It reads external files with materialization disabled and converts clipboard images with ImageIO. It rechecks the registered library, root, note and destination under the library mutation lock. Copies use the document writer’s temporary file staging and exclusive rename into `attachments` beside the note. Failed batches remove only matching file identities and empty directories they created. Standalone editors have no folder grant. Legacy drafts need a verified parent and still have no preview access until saved.

The editor records the visible paragraph independently of the selection. Reading anchors identify editor offsets so a background render cannot reinterpret them as rendered text. Live and Source preserve the top visible position on a switch. On a clean external reload the editor maps the selection and visible position through the source change. Older saved positions use the rendered document and heading context to find the corresponding source paragraph.

Local images resolve within the document’s library. The first local image request starts a file watcher. It checks file identity, modification time and size off the main thread and invalidates affected image paragraphs after replacement, removal or a missing file’s arrival. Switching to Source stops observation and clears the thumbnails. Fenced Mermaid previews use the network-isolated renderer. Failed previews keep their source visible. See the [standalone checks and release benchmark](../experiments/live-preview/README.md).

Live discovers pipe tables near the requested paragraph. It parses each candidate with swift-markdown. TextKit displays two to eight rows per attachment, with a shorter final section when needed. Wide tables use fewer rows per attachment to keep heavily wrapped sections small. All sections share column widths and can defer drawing until they appear. Each section maps a clicked cell back to its UTF-16 source offset. Entering the table reveals the entire block in the source typeface, including the alignment row. Character edits update its range without laying out the grid. Typing plain text directly above or below the table leaves the grid intact. Leaving the table restores the cached preview. After a body edit, Live reparses the changed rows under the same header and delimiter, reuses other cells and recalculates widths and UTF-16 offsets. A changed header, delimiter or row count triggers a full parse. If the caret moves below the block, Live resolves the final sections around the viewport to keep the caret visible.

The editor shares separate caches for table models and rendered section images across the document. Each has a 32 MiB cost budget. TextKit can retain offscreen attachments, so the attachments keep drawing instructions with bitmap caching disabled. Only the copies in the image cache can hold a rendered bitmap. Live applies the document size policy without separate limits on a table’s rows, columns, cells or source length. Malformed tables stay editable as text.

The MCP interface exposes library, document and tag discovery, metadata, search, outlines, document and section reads, backlinks and shared comments. Discovery reads the saved files under each authorized library root. It rechecks grants and exclusions after the scan, including for aggregate tag counts. A scoped request fails when its grant changes. An all-library request can recompute over the remaining authorized libraries once. The server never reads personal favorites or unsaved text into results, and it never requests iCloud downloads.

Markdown metadata uses the reader’s parser for tags and aliases. Backlinks resolve against the library’s filenames and available aliases and skip ambiguous targets. The result identifies both the source and target revisions. Outlines return opaque section identifiers scoped to the document revision. Reads return the current SHA-256 revision and context to distinguish repeated headings.

Content writes (`create_document`, `update_section`, `replace_report`) default to preview mode and commit only when `preview` is set to `false`. After checking access, pinning the library root and checking exclusions, a preview prepares the proposed bytes without taking write locks.

A content commit takes a shared `LibraryMutationLock` followed by a per-document `DocumentWriteFileLock`. It rechecks authorization, root identity and exclusions before preparing the write. For a section update, it then reads the file, verifies the revision and resolves the section, preserving all bytes outside that range. Before atomic replacement it rechecks endpoint lifetime, access, root and parent identities, exclusions and target bytes. On conflict, the server returns the current revision and requires a fresh read. Atomic replacement alone cannot prevent a race with an uncoordinated external writer.

`move_document` covers renaming and moving one existing Markdown note. The HTTP server, Claude Desktop extension, `neonink mcp` bridge and `neonink move` command share the same handler. `MCPDocumentMovePlan` checks both relative paths against the writable grant and pinned root. `LibraryItemPlan` checks identity and destination collisions. `LinkImpact` compares targets before and after the move. A stateless `preview_id` binds the two paths, library scope, sharing period, destination parent identity, file inventory, revisions and proposed link changes. Only the digest and the shared link changes leave the app. Committing requires the preview ID, a matching source revision and explicit consent for skipped items or links that cannot be repaired. The tool refuses an oversized proposal instead of silently truncating the set of writes.

The live workspace checks the editor, recovery drafts, pending operations and destination history. A detached handler without this coordinator fails closed. The durable review queue serializes pending submissions with the move. Under the exclusive `LibraryMutationLock` the native plan revalidates the inventory, workspace permit, grant, endpoint lifetime and path checks before an exclusive rename. The monitor waits for selection remapping, then reconciles by identity so private annotations, shared threads, favorites, reading positions and approvals follow the file. The move keeps the note’s bytes intact and creates no new revision. Each unambiguous incoming Markdown repair uses the pinned conditional writer and the normal agent activity and automatic review rules. A failed repair after the rename goes in `remaining_repairs`. There is no rollback over possible concurrent edits.

Local Markdown editing uses a native macOS 27 TextKit 2 plain-text `NSTextView` (`usingTextLayoutManager` enabled) with smart substitutions disabled, native undo, Markdown formatting shortcuts and paragraph-level jump back to the rendered view via `PassageParagraphResolver`. `SourceTextCodec` strictly validates UTF-8, normalizes line endings to LF during editing and re-encodes untouched lines byte-for-byte on save while preserving any UTF-8 BOM, uniform or mixed line endings (`LF`, `CRLF`, `CR`), trailing spaces and trailing newline presence. Opening and closing a document without edits leaves its bytes unchanged.

New Note creates an empty Markdown file immediately. The pinned writer checks the parent and creates a unique `Untitled.md` without overwriting an existing file or reusing earlier review or recovery history. The normal Live Preview editor opens the file. The selected title uses the library’s rename and link checks. It never becomes part of the Markdown. Only older, unfiled drafts still use the private note editor and require an explicit save to create a file.

For new and existing Markdown files, including those opened from Finder, `MarkdownEditorSession` schedules a save after a 650 ms pause or five seconds of continuous edits. Save, navigation and quit can request earlier writes. The session waits for a pending write or rename before saving further edits. A conflict pauses automatic writes until the writer resolves it.

Unsaved edits debounce into `EditorDraftStore` (`Drafts/`) with monotonic version gating and flush on document switch, window close, return to reader and bounded two-phase quit, where `ReaderWorkspaceQuitCoordinator` flushes pending drafts before shutting down the MCP server. `HumanMarkdownSaveService` and `MCPWriteService` both use `PinnedDocumentWriteTransaction` for descriptor-based path checks, canonical filename preservation, target write-permission checks before staging and commit, and atomic replacement. Both take the shared `LibraryMutationLock` and serialize writes with the same per-document `DocumentWriteFileLock`. If write access is lost or the target’s POSIX permissions change during staging, the save stops before replacement. The editor keeps unsaved text in memory and tries to persist a recovery draft. When draft storage is unavailable, the editor warns the reviewer that edits remain in memory only. Human saves reauthorize against live library registration in `PersistenceStore` independently of MCP grants and add no automatic **Inbox** entries. See [what agents can access](agents/access.md) for each library grant.

Every human save requires the base SHA-256 revision. When disk bytes change externally or through an agent write, the save conflicts, the draft remains recoverable and `EditorConflictView` opens a side-by-side merge and diff workspace comparing the draft against disk. Saving after conflict review passes the compared on-disk revision so a further disk edit still triggers a conflict. Choosing the on-disk version requires explicit confirmation before reloading and discarding the draft. When no unsaved draft is open, the app coalesces filesystem events, refreshes the reader, preserves its anchor and tracks changes since the last read.

## Agent submissions and Inbox

Your **Inbox** is dedicated to agent submissions, covering both Markdown and HTML files. Agent saves stay out of **Inbox** unless the writable library’s grant in `MCP/access.json` has `automaticReview` enabled. Missing values default to off. Changing access to read-only or revoking it clears this choice. Previews, unchanged or failed writes, and human or ordinary filesystem edits stay out of your **Inbox**. An agent with read/write access can also write a file directly to an authorized library and submit it through `request_review` using its relative path and current `expected_revision`. One example is a benchmark report with interactive charts in a single HTML file. No companion Markdown file is required.

Neon Ink records up to 1,000 MCP and CLI saves and moves across libraries in `MCP/activity.json`, oldest first. Each entry contains a unique ID, library ID, canonical relative path, original path for a move, operation, previous and resulting revisions, timestamp and optional self-reported metadata. The store serializes writers with `activity.lock` and replaces the file atomically. A missing or corrupt snapshot starts empty. Recording failures never change the save result. Removing a library clears its entries.

Agents replace entire HTML files under the same root checks and revision safeguards as Markdown edits. Submissions and optional self-reported submission metadata persist durably in local app storage outside user documents and outside `search.sqlite` so the app can pick them up after launch. Neon Ink treats those fields as unverified context and never launches external applications or executes shell commands from them. **Inbox** keeps one pending entry per document. A follow-up `request_review` call can add submission details to an existing entry without creating a duplicate. If a later edit leaves a request pending, the entry stays in **Inbox** marked **Modified since submission**. **Changes** reloads local agent history off the main actor when the pane opens, the catalog refreshes or an embedded writer signals a save. It matches the latest record for each library and path against the scanner’s content revision. Only an exact match replaces the file’s modification-time entry. Other records remain unavailable. The list groups records by client-supplied agent name and session provider and ID within the selected scope. Comparisons use the reader’s existing last-read source. Opening a file marks it read, an explicit Inbox action marks that submission reviewed, and human revision approval remains separate. A replacement never inherits review or approval from its predecessor.

Review, Reopen, Undo and bulk review carry the displayed file revision, file generation and submission generation. The Inbox store checks all three before each decision. This protects a new submission even if the file returned to earlier bytes or the agent submitted an existing personal edit. Adding details to the same submission keeps its generation.

HTML files open in an isolated preview. The reader’s JavaScript setting applies regardless of who submitted the file or whether a reviewer approved it. Feedback stays outside the file so an agent can replace it without losing comments.

## HTML isolation

**Settings → Privacy → Run JavaScript in all HTML files** is on by default. It applies to every HTML file, including revisions. Changing the setting replaces the open preview. The app uses a non-persistent `WKWebView` and applies the script policy to each navigation. Switching libraries also replaces the web view so the new file has its own file access scope.

Before loading an HTML file, `IsolatedHTMLPreviewController` installs WebKit content rules that block network requests. It also sets WebKit’s security restriction mode to `.lockdown` at creation and on navigation to disable WebRTC. If the rules cannot be installed, the app offers the source view. The controller scopes local assets to the library root and limits navigation to the current file and its fragments. Popups, form submissions, downloads and access to native files through an upload control are blocked.

Selection, passage navigation and highlights use a private `WKContentWorld` with a generation-checked message handler. The bridge runs even when page scripts are off. When scripts are on, a native AppKit overlay draws passage highlights outside the page. Each preview owns its web view and overlay. It never sends note bodies, comments or approval records into the page. The page has no filesystem or MCP bridge. Search and MCP text extraction read the saved HTML without running JavaScript.

On interactive pages, the bridge accepts new selections during trusted input and checks the captured text again before jumping or highlighting. It excludes text inside shadow roots. The overlay clips text rectangles to the viewport and scroll containers. Complex clipping paths and overlapping elements can still affect placement.

Quitting Neon Ink stops the renderers and the local MCP server.
