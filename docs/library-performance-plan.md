# Library performance and correctness

This plan records the starting point at `2c216885`. See [implementation results and benchmarks](library-performance-results.md) for what changed and what still requires a full scan.

**An ordinary edit should cost roughly the work of verifying and updating the affected notes.** People can point Neon Ink at an existing directory without preparing the folder. Markdown and HTML on disk remain authoritative. Keep workspace files and indexes in Application Support, outside user libraries.

## Scope and sequence

| Order | Work | Observable result |
| --- | --- | --- |
| 1 | Correct watcher delivery and recovery | Moving a parent folder or losing a notification cannot leave a silently stale library. |
| 2 | Query collection membership directly | A saved collection gets the correct IDs without ranking every hit. |
| 3 | Move scan baselines, reading positions and Inbox records to SQLite | Saving a position or marking a note read touches only the affected records. Grant checks skip the inventory and reading history. |
| 4 | Verify and index batches of edits | Two eligible replacements visit two files. A 21st path no longer forces an inventory walk by itself. |
| 5 | Apply changes only to affected state | An ordinary content edit leaves unrelated lists, folder trees, library caches and review records alone. |

Land each step with its regression tests. Steps 1 and 2 can ship independently. Test 3a–3d separately and ship them together after 3e as the only planned beta format break. Step 4 builds on watcher recovery in step 1 and scan checkpoints in 3b. Step 5 connects the Inbox storage from 3d to the changes identified in step 4. Split scanner and index work into separate reviews within step 4.

Keep Swift, the existing SQLite and FTS5 stack, and full scans for discovery and recovery. Defer portable settings, `.neonink`, historical event replay, a new database library, and a cached startup UI. Measure real startup and editing throughout.

## Before changing behavior

Extend the opt-in [workspace benchmark](../Tests/NeonInkAppTests/WorkspacePerformanceTests.swift) with temporary synthetic notes and private app state. First capture a baseline on the same machine and build configuration. Keep generated fixtures and captures out of Git.

- Use 1,000 and 10,000 notes for rapid feedback. Repeat at 50,000 for scale and 120 for small-library regressions. Include ten libraries of 1,000 notes and an external APFS volume.
- Separate file visits, hashes, index reads, changed rows, bytes written, full sorts and cache invalidations. Time monitor reconciliation, app publication, review, index and persistence separately. Include the cost of writing the new checkpoint. Track main-actor stalls during an actual edit in Instruments. Exclude fixture setup.
- Time first open, unchanged relaunch and relaunch after external edits. Record time to the first usable note and time until search is current separately. A faster workspace save alone says little about startup.
- Keep the full scan and ranked search as reference implementations in tests. Compare complete results after each operation and after reopening. Use deterministic work counts and correctness assertions in CI. Record Release medians, sample counts and ranges on an idle Mac.

The initial M4 Pro Release measurements used short synthetic notes. At 10,000 notes, two edits opened 10,000 files and hashed two. A single changed reading position took 56.5 ms to save. At 50,000 notes, applying a one-file snapshot took 1.10 s after reconciliation. These measurements include different kinds of work and cannot be summed into UI latency.

## 1. Make the watcher reliable

Start in [FSEventsWatcher](../Sources/NeonInkCore/Changes/FSEventsWatcher.swift) and [LibraryChangeMonitor](../Sources/NeonInkCore/Changes/LibraryChangeMonitor.swift).

- Add `kFSEventStreamCreateFlagWatchRoot`. Exercise an edit as a positive control, then move the root and its parent separately. Revalidate the registered identity, stop trusting the old path and re-establish observation on a verified reconnect. A replacement at the old path cannot inherit permissions.
- Give each library a monitoring session and successive change numbers. Keep the existing per-library ordering. Consumers apply an update only to its expected predecessor. Track any dropped library outside the bounded event queue and wake the consumer to reconcile that library, even if it never produces another event. A new or lagging subscriber must be able to recover from a current snapshot. Never replay an old rename onto a newer state.
- Preserve the last verified snapshot on an unavailable root, dropped OS events or a failed scan. Request full verification after a gap. An unreadable child is unknown, never evidence of deletion. Only publish readable siblings independently when the scanner can identify the exact unknown paths or subtrees and every consumer can preserve them. Otherwise retain the current failed-scan behavior and retry. Keep strict callers that require complete discovery.

**Exit check.** Reproduce parent moves, root swaps, dropped events, a stalled subscriber with 80 libraries and a 64-event buffer, cancellation, permission denial and restoration. All libraries converge without another edit. No false delete, renamed annotation, stale grant or lost draft. Preserve the distinctions in [monitor tests](../Tests/NeonInkTests/Changes/LibraryChangeMonitorTests.swift) and [cloud tests](../Tests/NeonInkTests/Changes/CloudLibraryTests.swift).

## 2. Give collections an ID query

Add a membership operation beside `matchCount` in [TagSearch](../Sources/NeonInkCore/Search/TagSearch.swift). Share the parsed predicates and bindings with ranked search. Select library and path once, omitting ranking, snippets, sorting and pagination. Keep [the coordinator](../Sources/NeonInkCore/M2IntegrationAdapters.swift) responsible for recovery, cancellation and waiting for rewritten revisions. Interactive search keeps its existing order and snippets.

Apply current library scope and exclusions even when the index is behind. Compile literal component rules once per scope and use the existing matcher for globs and subpaths. Intersect hits with eligible current documents, then apply [private reading filters](../Sources/NeonInkCore/SavedSearch+Evaluation.swift). Reuse a scope set only while its root, exclusions, inventory and availability remain current. Count and list must agree, allowing for the intentionally retained open row.

**Exit check.** Compare exact ID sets with the old path for rare and broad tags, nested and negative tags, text, untagged, task, attachment and date filters. Cover more than 1,024 hits, Unicode, multiple roots, offline folders, changed exclusions, midnight, pending tag renames and cancelled requests. With valid membership cached, a read or star alone must not issue a full-text query. Extend [collection tests](../Tests/NeonInkAppTests/CollectionTests.swift) and [search filters](../Tests/NeonInkTests/Search/SearchFilterTests.swift).

## 3. Move scan baselines, reading positions and Inbox records to SQLite

### 3a. Establish the new workspace and storage boundaries

Use a fresh versioned directory such as `Application Support/NeonInk/Workspace-v3/`. Make the cut once. No legacy decoder, migration, dual writes or deletion of earlier state. Document the reset before shipping. People re-add folders and reauthorize agents. Previous favorites, positions, collections, reviews, annotations and unsaved drafts stay in the earlier workspace and do not appear in the new one. Never overwrite the old drafts or silently discard a damaged current workspace.

| Storage | Responsibility |
| --- | --- |
| [Workspace JSON](../Sources/NeonInkCore/PersistenceStore.swift) | Keep registrations, root identities, pending removals, preferences, navigation, favorites and saved collection definitions. |
| Private SQLite tables | Store reading positions, Inbox records, read receipts, history, pending rename operations and retained-source metadata durably. Keep the scan checkpoint in separate tables with its own verification rules. |
| `search.sqlite` | Keep search and backlinks disposable. Rebuilding search must leave private records and scan checkpoints intact. |
| Protected local files | Keep retained source text in bounded snapshot files. Preserve separate storage and access checks for drafts, grants, annotations and human approvals. |

Centralize default path selection. Update [the desktop helper](../Sources/NeonInkDesktop/DesktopEndpoint.swift), [path-bound credential lookup](../Sources/NeonInkDesktop/MCPTokenStore.swift) and [Inbox defaults](../Sources/NeonInkCore/Review/ReviewInboxStore.swift) together. Preserve injected test paths. Start with no grants and the server off. A missing registry beside current durable data is a recovery case.

Use the existing SQLite stack with serialized writes off the main actor. Commit related private records together. Preserve [operation receipts](architecture.md#annotations-anchoring-and-shared-feedback) for changes spanning SQLite and other files. A retry after a crash must be safe even when some participants have already committed.

### 3b. Save scan baselines independently

A scan baseline is the last verified inventory of a folder. It helps Neon Ink recognize what changed while the app was closed. Remove `libraryBaselines` from the persisted workspace snapshot and its save call sites.

Load [baseline records](../Sources/NeonInkCore/Changes/DocumentRevision.swift) per library, keyed by library and relative path. Bind the checkpoint to the root, exclusions and a committed generation. Include revision, file identity, size, precise time, write generation and pending cloud or history evidence. Apply changed rows and advance the generation in one transaction. Advance only after dependent durable work succeeds or can be replayed. A stale, missing or invalid checkpoint requires verification. Keep review evidence independent of checkpoint recovery.

### 3c. Persist one reading position at a time

Remove the reading-position dictionary from [serialized library records](../Sources/NeonInkDocuments/LibraryModels.swift). Fetch the anchor for the note being opened. Keep the [250 ms save delay and explicit flush](../Sources/NeonInk/AppStore.swift), coalesce changes by document and write only changed anchors. A position-only save must skip workspace JSON entirely.

Key positions by library and relative path. Carry them across verified moves, including swaps. Guard queued writes against a rename, a replaced root or a removed library so they cannot recreate obsolete records. Flush pending positions before quit. Confirm rapid navigation and a relaunch restore the last committed position for each note.

### 3d. Persist Inbox records, read history and retention accounting

Keep the [Inbox API](../Sources/NeonInkCore/Review/ReviewInboxStore.swift). Replace [whole-store JSON saves](../Sources/NeonInkCore/Review/ReviewPersistence.swift) with transactions over affected rows. Avoid copying the entire in-memory store to make one change.

- When a view qualifies for automatic read tracking or someone marks a note read, validate the expected revision. Commit its read revision, generation and timestamp with any new history entry. Repeated receipts for the same revision and generation must not duplicate history. Preserve [deferred reads](../Sources/NeonInk/ReviewInbox/InboxReadState.swift) when scanning lags behind the reader.
- Keep the first scan silent. Only agent submissions create Inbox items. Keep read, reviewed and approved states distinct. Commit pending rename operations with the affected Inbox records so interrupted moves can resume.
- Track retained snapshot bytes and count transactionally. Index snapshots by capture time, library and path to evict the oldest deterministically without visiting every document. Enforce existing size, age and history limits. Stage new files before committing references, delete superseded files after commit and recover orphaned files on restart.

### 3e. Verify the complete beta format

At 50,000 saved positions, the earlier Release benchmark measured 167 ms to rewrite the position history as JSON even after removing the scan inventory. The single-row SQLite prototype took 0.20 ms. Marking one note read in a library of 50,000 notes took 515 ms **without** retaining source. The Inbox implementation still needs its own SQLite measurement.

- **Measure the real paths.** Repeat the benchmark matrix above with one saved position and with a position per note. Measure automatic and manual reads with and without retained source, including eviction at the retention limit. Record transaction time, rows visited and changed, bytes written, launch cost and main-actor stalls.
- **Check the amount of work.** One changed position writes one anchor. A read touches the target, applicable history, retention counters and actual evictions. Neither operation walks the inventory or rewrites workspace or Inbox JSON. Grant checks read no scan, position or Inbox rows. Replace [JSON file identity assertions](../Tests/NeonInkTests/Review/ReviewInboxStoreTests.swift) with checks for committed changes, unchanged scans and durable results after reopening.
- **Check recovery.** Test an empty install, populated older workspace, helper path parity, revocation, removal, exclusion changes, offline relaunch, rename while closed and search-cache loss. Interrupt writes before and after commit and during snapshot cleanup. Exercise [rename recovery](../Tests/NeonInkAppTests/InterruptedRenameTests.swift) and [Inbox reconciliation](../Tests/NeonInkTests/Review/ReviewInboxReconciliationTests.swift). Check for lost positions, duplicate history, misattributed snapshots and unintended approvals after restart.

## 4. Verify and index multiple edits together

There are two separate decisions. The scanner currently has a shortcut for one eligible replacement. The index coordinator separately caps targeted work at 20 paths. Fix and measure each decision independently.

**Scanner.** Extend the existing [replacement checks](../Sources/NeonInkCore/Changes/LibrarySnapshotScanner.swift) to a set of known, existing local files. Coalesce duplicate paths, pin the root once, verify ancestors and file identity, and recheck the batch before publication. Maintain an identity lookup to catch collisions without searching all documents per path. Publish one patch against the previous generation. Preserve new invalidations received during the scan.

For these edits, compare just the before and after records to produce the change set. Calling the [full reconciler](../Sources/NeonInkCore/Changes/LibraryReconciliation.swift) would still build metadata maps for every file. Include metadata-only changes even when the content revision is unchanged.

Fall back on ambiguous swaps, additions, removals, hard links, symlinks, hidden or newly excluded items, changed ancestors, cloud or network uncertainty and missing watcher coverage. A directory event requires discovery. Reuse unchanged hashes only with adequate write-generation evidence. Keep full hashing for manual recovery and history gaps. Never infer sameness solely from size and modification time.

**Index.** Replace the fixed 20-path decision in [enqueueSync](../Sources/NeonInkCore/M2IntegrationAdapters.swift) with a choice between verified batch work and full sync. Start with one transaction for a trusted batch of existing replacements in [SearchIndexSynchronizer](../Sources/NeonInkCore/Search/SearchIndexSynchronizer.swift). Use measured crossover points by library size and fraction changed. Prefer full sync for uncertain work or when cheaper. Preserve coalesced dirty paths and discard stale snapshots. A newer edit during indexing must survive for the next pass.

**Exit check.** Extend [reconciliation tests](../Tests/NeonInkTests/Changes/LibraryReconciliationTests.swift) and [index recovery tests](../Tests/NeonInkTests/Search/SearchCoordinatorRemediationTests.swift). Exercise 1, 2, 20, 21 and 100 changes, a checkout, rename chains, equal-size edits with restored timestamps, races, cancellation and queued work without a usable snapshot. Two eligible replacements open two documents in the scanner. On the 10k and 50k fixtures, 21 ordinary replacements avoid a full pass. Check every indexed revision, date, tag and affected backlink against a rebuild. A failure leaves the last committed index intact.

## 5. Apply the verified changes once

Extend [LibraryReconciliation](../Sources/NeonInkCore/Changes/LibraryReconciliation.swift) with explicit coverage and folder changes. Preserve the full snapshot for recovery. Use [LibrarySnapshotCoordinator](../Sources/NeonInk/LibrarySnapshotCoordinator.swift) for ordering and root rechecks. Add an incremental route to [LibrarySnapshotProjection](../Sources/NeonInk/LibrarySnapshotProjection.swift) and [AppStore](../Sources/NeonInk/AppStore.swift). Avoid copying a complete dictionary or array for each changed file.

| Change | Work to perform |
| --- | --- |
| Position or read receipt | Use the targeted writes from 3c and 3d. Refresh only dependent reading filters. Leave discovery, FTS and the folder tree alone. |
| Content at the same path | Update the document, affected metadata, review revision, search, links and relevant list rows. Keep path order and folder structure. Refresh tag membership only when extracted tags change. |
| Modification time only | Update date filters, display and date ordering. Preserve content approval. |
| Move, availability or scope | Refresh affected paths, navigation, link targets and eligibility. Use existing move receipts and fall back to full reconciliation where needed. |

Give the Inbox an explicit update method for surviving changed documents. Passing a subset to its complete-snapshot API could mark omitted notes deleted. If a consumer fails or misses a generation, reconcile it from its last committed state before accepting further patches. Preserve the [existing lifecycle handling](../Sources/NeonInk/AppStore+M4Lifecycle.swift) for swaps, drafts and annotations. Keep authorization and review decisions bound to freshly verified facts. An observed edit followed by a revert still invalidates the original approval.

**Exit check.** One ordinary body edit triggers no full path sort, tree rebuild, all-document review projection or unrelated library cache flush. Compare the visible catalog, tag counts, saved collections, Inbox, approvals and retained drafts against full reconciliation before and after restart. Measure remaining serialization separately.

## Verification before release

Run the [focused checks](../script/README.md#scriptcheck) for each change and `script/verify` on the integrated app. Repeat the [Release workspace benchmark](../script/README.md#workspace-performance) and compare work counts, timings and correctness with the baseline. Check real typing, scrolling, switching notes and restoring a library in Instruments. Verify a second clean profile opens the same ordinary folder, all source files remain byte-identical during browsing and indexing, and cloud-only files stay undownloaded. Report any remaining full-library work and why it is needed.
