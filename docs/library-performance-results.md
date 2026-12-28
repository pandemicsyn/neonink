# Library performance and correctness results

Neon Ink still opens an existing folder in place. Markdown and HTML on disk determine what the library contains. The index, scan checkpoints and reading state live in [Application Support](architecture.md#local-data-and-permissions). A second installation can index the same files with its own settings and permissions. The [beta reset](install.md#install-the-beta) leaves the earlier workspace on disk.

The [five changes](library-performance-plan.md#scope-and-sequence) let a watcher report edits at known paths without requiring a complete scan. Search verifies each changed batch against the previous index and the app updates affected rows, review records and views. Saved collections request matching IDs without paging through ranked results. Reading positions and read receipts have their own transactions.

## Before and after

The table compares Release builds on the same M4 Pro Mac with 64 GiB of memory, macOS 27.2.1 and Swift 6.4.4. The baseline was `2c216885`. The new build was `d65b4b14`. Both used a local APFS library of 50,000 synthetic notes, about 1 KB each, with nested folders, repeated filenames, tags, aliases, links and tasks. Each cell gives the median and observed range of three runs after one warmup. Tests ran serially and checked for competing builds and CPU activity before each scenario. The two builds ran in separate sessions. Treat small differences with caution.

| Operation at 50,000 notes | Before (ms) | After (ms) |
| --- | ---: | ---: |
| Reconcile two edits | 8,614 (8,480–8,851) | 7.62 (7.62–7.82) |
| Index one edit | 2.73 (2.54–3.24) | 3.39 (3.15–3.48) |
| Index 20 edits | 34.68 (31.27–37.56) | 17.49 (17.02–17.91) |
| Index 21 edits | 2,264 (2,256–2,276) | 17.95 (17.86–19.24) |
| Find every ID matching `tag:work report` | 4,875 (4,819–4,984) | 51.76 (51.66–51.80) |
| Find unread `tag:work` notes, including eligibility | 1,200 (1,182–1,218) | 77.78 (77.78–77.80) |
| Load the tag inventory | 379.9 (379.7–400.4) | 77.03 (75.43–79.30) |
| Save one reading position | 290.5 (290.0–306.1) | 0.109 (0.099–0.132) |
| Record a read without retaining text | 514.6 (500.6–556.8) | 0.833 (0.735–0.937) |
| Check a read grant for MCP | 194.6 (187.4–197.9) | 0.264 (0.261–0.304) |
| Apply one edit through indexing and flush | 1,238 (1,205–1,298) | 54.70 (52.81–56.50) |
| Reopen the last note | 683.5 (682.9–694.0) | 100.0 (98.30–106.0) |
| Reopen the full list | 9,371 (9,201–10,502) | 8,816 (8,797–9,130) |
| Finish indexing on reopen | 11,790 (11,659–13,182) | 11,166 (11,099–11,519) |

- Reconciliation starts after the file write. The indexing rows time a separate call after reconciliation. The one-edit total measures the whole path from reconciliation through app updates, Inbox and checkpoint work, index completion and an explicit state save. Each total already includes the earlier stages.
- The text query matched all 50,000 notes. The unread collection matched 37,500. Each check requested every matching ID. The new build displaced the previous cached result before each measurement. The earlier build had no result cache. The unread time includes constructing the eligible set. Interactive search still ranks results and supplies snippets.
- Saving a position compares the old workspace save, which included the scan inventory, with a committed SQLite row update. A separate connection read back the anchor. Checking an MCP grant excludes opening and reading the note itself.
- Reopening starts at app store construction with a saved selection. Note and list readiness measure in-memory data. Search readiness waits for indexing. All three share one start time and exclude window presentation.

## What determines the cost

| Notes | Reconcile two edits (ms) | Index 21 edits (ms) | Match tag and text (ms) |
| ---: | ---: | ---: | ---: |
| 120 | 32.40 → 1.33 | 10.35 → 13.90 | 1.10 → 0.223 |
| 1,000 | 209.2 → 1.37 | 52.72 → 15.21 | 8.35 → 1.12 |
| 10,000 | 1,622 → 1.89 | 453.3 → 17.99 | 262.2 → 9.83 |
| 50,000 | 8,614 → 7.62 | 2,264 → 17.95 | 4,875 → 51.76 |

Each row compares the old and new medians. The first three sizes use five measured runs each. Indexing 21 replacements alone cost 3.6 ms more on the smallest library. Reconciliation saved more than that. Adding the two timed calls **within each run** before taking the median gives 44.8 → 24.0 ms at 120 notes and 10.81 s → 35.0 ms at 50,000. This calculation excludes the app's work to publish the results.

For two known replacements at 50,000 notes, the scanner opened two files and hashed both. The baseline opened all 50,000 and hashed two. A single-file index call became slightly slower. Across reconciliation and indexing together, one edit fell from 131 to 10.6 ms at 50,000 notes and took an extra 0.2 ms at 120 notes (2.6 → 2.8 ms).

### What still takes time

**Opening a library still requires verification.** The unchanged 50,000-note relaunch opened all 50,000 files and reused their hashes. Initializing the store fell from 669 to 98 ms. The scan inventory no longer loads with the workspace. The Inbox still loads its records on the main thread, now from SQLite. Separate tests measured the workspace load at 188 → 0.23 ms and the Inbox load at 522 → 97 ms. Those timings do not add up to an exact breakdown of launch time. The launch fixture had no saved positions or read receipts. The list and index still wait on the filesystem. In one first-time run, the list was ready after 10.50 seconds and search after 19.11 seconds. That run hashed every note. A new folder, an uncertain move or a gap in watcher coverage can also require a full scan.

Search completion can precede the final checkpoint. After search, the test checked every tag match and waited for snapshot publication to finish. This last check completed at 12.36 seconds on an unchanged relaunch and 20.29 seconds on the first launch. The interval includes the query, so it cannot isolate the cost of writing the checkpoint.

**File creation, renames and deletions still require discovery.** At 50,000 notes, checking the folder after a single addition took 8.14 seconds. A rename and a deletion each took 8.20 seconds. The scanner visited the entire folder, hashing one file on add or rename and none on deletion. Updating search once that information was available took 5.5–6.2 ms. The scanner has to establish which paths exist before it can safely apply a change to the catalog.

**Large collections still have large results.** Building the eligible set for 50,000 notes took 22.0 ms. Applying the unread filter alone with both sets available took 6.4 ms. [Collection tests](../Tests/NeonInkAppTests/CollectionTests.swift) check that changing read or favorite state reuses membership and eligibility for both the count and list. Interactive search still has to rank its matches. In a separate [workspace benchmark](../Tests/NeonInkAppTests/WorkspacePerformanceTests.swift), a Quick Open query matching all 50,000 filenames took 239 ms (median of five runs).

**Publishing an edit involves more than indexing.** The one-edit test changed a tag, reconciled the note, applied the result, waited for search and explicitly saved state. The median of the largest observed gaps between main-actor samples fell from 339 to 10.7 ms. The probe requests a sample every 2 ms. A scheduling gap can include work outside the app and does not directly measure dropped frames.

### When to index individual paths

A complete folder scan can supply the full list of names. A snapshot that only rechecked individual notes inherits the previous list. A full sync would have to discover the names again, even when it could reuse some verified file revisions. The index now uses the same inventory check to estimate the work and to perform it.

We compared forced strategies on build `0e1a4b4d` before changing the planner. With 21 replacements in 120 notes and an inherited listing, targeted work took 13.4 ms and a full sync took 30.6 ms. The [regression test](../Tests/NeonInkTests/Search/SearchReplacementBatchTests.swift) checks that only 21 metadata rows are visited and compares the result with a rebuild.

| Replacements with inherited names | 120 notes | 1,000 notes | 10,000 notes |
| --- | ---: | ---: | ---: |
| 50% changed, targeted / full (ms) | 32.8 / 36.1 | 208 / 227 | 1,608 / 2,082 |
| 75% changed, targeted / full (ms) | 46.2 / 40.2 | 283 / 261 | 2,380 / 2,413 |

These are medians of five measured pairs at 120 and three at the other sizes. At 75%, the two smaller libraries favored a full pass. At 10,000 notes the two strategies were close. The [strategy benchmark](../script/README.md#choosing-between-targeted-indexing-and-a-full-sync) alternates order, checks the metadata row count and compares every indexed revision after each sync.

**With a fresh complete scan**, the smaller fixtures differed at 10% changed. A full sync won at 120 notes (7.56 ms versus 8.47 ms for targeted work). At 1,000 notes, targeted work was slightly faster (53.0 ms versus 56.8 ms). A full pass won at 25% changed in both sizes, taking 79 ms versus 120 ms at 1,000 notes. These comparisons used three measured pairs per size.

The planner targets up to **10%** with a reusable inventory and **50%** when a full pass needs discovery. These are heuristics for eligible edits. Uncertain paths, a changed root or a missing predecessor still trigger verification.

### Reading state and file writes

With 50,000 existing positions, updating one took 0.103 ms. The earlier JSON history without the scan inventory took 167 ms (five baseline runs and three SQLite runs). Recording a read with the note's source retained took 5.01 ms, including writing the snapshot. Each saved position uses its own library and path. The [editor relaunch checks](../Tests/NeonInkAppTests/AppEditorControllerTests.swift) also cover repeated launches with wrapped lines in Live and Source. The editor waits until the window has a usable width to position the saved line.

A separate 50,000-note run measured the change in the test process's logical write counter around each call. Median deltas were 4,120 bytes for a position, 45,068 for a one-file scan checkpoint, 65,548 for a read and 155,660 for a read with retained source. A control lookup recorded zero. These values include SQLite journal activity and can vary with page boundaries and checkpoint timing. They do not measure physical drive writes.

### Other library layouts

With ten folders of 1,000 notes each, the median unchanged relaunch took 31 ms for the selected note, 713 ms for all lists and 1.02 seconds for search. The comparison used five runs, with the same total note count as the single 10,000-note fixture. Folder count changes how much work can happen concurrently.

On external APFS storage at 10,000 notes, two replacements opened two files and took 2.09 ms. Indexing 21 edits took 30.6 ms and the tag-and-text query took 9.32 ms (five runs each). The median of three unchanged relaunches improved from 149 to 27 ms for the note, 1.89 to 1.58 seconds for the list and 2.34 to 1.94 seconds for search.

## Checks in the app

The [app benchmark](../Tests/NeonInkAppTests/LibraryPerformanceTests.swift) used the later editor build (`2b0b3e78`), shorter notes and two controls. One control lacked the requested tag and the other lacked the text. The table and timings below use three-run medians after a warmup at 50,000 notes. The `tag:work report` query returned all 49,998 expected IDs in 41.68 ms. Each edit in the table was an atomic replacement of an existing file. The test checked the entire catalog and every indexed revision after each batch.

| Edits | Files opened and hashed | Index metadata rows visited | Inbox rows written | Scan through flush, median and range (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 1 | 1 | 22.11 (21.66–22.48) |
| 2 | 2 | 2 | 2 | 23.19 (23.12–23.56) |
| 20 | 20 | 20 | 20 | 35.84 (35.52–36.72) |
| 21 | 21 | 21 | 21 | 37.10 (36.13–37.17) |
| 100 | 100 | 100 | 100 | 84.46 (83.56–86.23) |

For the read and eviction tests, the retained sources were just 54 bytes. The test capped retention at 12 snapshots and 256 bytes per note to exercise eviction and oversized notes. The defaults are 500 snapshots, 32 MiB total and 512 KiB per note. With that test budget full, recording a read and evicting the oldest source took 3.75 ms. Each eviction transaction considered one eviction candidate, wrote two document rows and inserted one history entry. The test reopened the database and checked read status, history and the retained bytes.

| Action | Retained text (ms) | Above the test’s 256-byte limit (ms) |
| --- | ---: | ---: |
| Open a note and automatically mark it read | 6.26 | 2.18 |
| Manually mark an open note read | 5.21 | 0.59 |

The test also reopened the library after two notes changed while the app was closed. It visited all 50,000 files and hashed two. The selected note’s rendered content was ready after 100.2 ms. The test observed both catalog publication and search completion by 9.81 seconds. The unchanged run reused every hash and reached those same points at 99.2 ms and 9.67 seconds. These checks wait for publication before recording search readiness. They use a different endpoint from the before-and-after table.

### Editor and reader

In three separate Release runs, the [typing test](../Tests/NeonInkAppTests/AppEditorControllerTests.swift) inserted and deleted text at the start, middle and near the end of each note. Each run measured 120 edits per size and mode, including layout and drawing into a bitmap. The table shows the median of the three first draws and the median of the three 95th percentiles for each mode.

| Approximate note size | First Live draw (ms) | Live edit p95 (ms) | Source edit p95 (ms) |
| --- | ---: | ---: | ---: |
| 50 KiB | 113 | 6.00 | 3.73 |
| 500 KiB | 155 | 7.52 | 5.08 |
| 2 MiB | 469 | 9.69 | 7.35 |

A separate [reader test](../Tests/NeonInkAppTests/ReaderPerformanceBenchmarkTests.swift) painted the first viewport of a 2 MiB plain Markdown note in 85 ms. Each run checked that the viewport moved during 30 scroll steps of 240 points. The median p95 step took 1.28 ms. These measurements use different notes for reading and editing. All draws are offscreen, so display latency is outside the measurement.

### Main thread work

We recorded six separate Instruments Time Profiler traces for typing, switching editor modes and notes, rapid navigation, reading, relaunch and edit batches. The traces cover the whole test process, including fixture setup and correctness checks. We timed the runs above without Instruments.

In the 10,000-note edit trace, all 3,540 samples that included the blocking scanner and all 2,206 that included search document preparation were on other threads. All 402 main-thread samples that included sorting the full catalog came from the benchmark comparing the result with a complete sort. No main-thread sample included `sqlite3_step` in that trace.

The 1,000-note launch trace did show [Inbox records loading](../Sources/NeonInkCore/Review/ReviewDatabase+Documents.swift) on the main thread during store initialization. That work still grows with the number of records. Sampling can miss short calls. The counts show where work ran and cannot establish latency or prove that a call never occurred.

### Correctness checks

- Two fresh profiles opened the same ordinary folder. Both discovered the expected four Markdown and HTML documents and the same two tag matches. Neither imported a saved collection from a pre-existing hidden folder. File contents and the directory listing stayed identical.
- The live watcher detected a parent directory move in three of three trials after a control edit, up from zero of three.
- In a separate 1,000-note test, we changed a note without changing its size, restored its modification time and created a folder. We called the scanner directly with no dirty paths. It detected the edit on rescan. The baseline missed it.
- In the 10,000-note Git fixture, switching branches changed 100 notes. From the start of the switch to seeing every expected revision through the watcher took 375 ms, down from 1.98 s. The subsequent search update took 61.5 ms, down from 475 ms. The test then checked the complete index against disk-derived revisions.
- A simulated file provider reported 750 cloud-only files and 250 local files. The scanner opened and hashed 250. The tag index returned 250 matches for `work`. There were no download requests. A real iCloud account was outside this test.
- A synthetic test put a workspace marked with the prior schema version, an unsaved recovery draft and a read/write grant in the earlier location. Neon Ink left those files intact and opened setup with no grants. Adding the folder listed both the Markdown and HTML files and made the Markdown note findable by tag. The second launch restored the new workspace. The [setup test](../Tests/NeonInkAppTests/WelcomeFlowTests.swift) compares the files before and after.
- In the Mac app, external tag edits refreshed the open tag browser and a saved collection across folders with duplicate note names. A wrapped paragraph returned to the same position after relaunch and stayed there when an external edit removed another note from the collection.

## Repeating the measurements

Run [the Release benchmarks](../script/README.md#workspace-performance) on an idle Mac. The in-repo tests generate shorter notes with negative controls for collection matches. They exercise automatic and manual reads, retained source eviction, edits while the app is closed and opening the reader. Use their results to track the same fixture over time. The before-and-after table above used a separate matched workload so that the earlier app could run the same operations.

Keep generated notes and private profiles outside your checkout. Check result sets, reopened state, file visits, hashes and affected rows before comparing time. The measurements describe this Mac and these fixtures. Network storage, iCloud sync between devices and substantially different note sizes can change the results.
